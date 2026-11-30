@echo off
setlocal DisableDelayedExpansion
title Samuka Estudio V2 RC5
set "SAMUKA_LAUNCHER=%~f0"
set "SAMUKA_MODE="
if /I "%~1"=="--reset-pairing" set "SAMUKA_MODE=--reset-pairing"
if /I "%~1"=="--setup" set "SAMUKA_MODE=--setup"
powershell.exe -NoLogo -NoProfile -Command "$s=[IO.File]::ReadAllText($env:SAMUKA_LAUNCHER); $p=[regex]::Split($s,'(?m)^::SAMUKA_PS\r?$'); $q=[regex]::Split($p[1],'(?m)^::SAMUKA_PY\r?$'); try { & ([scriptblock]::Create($q[0])) } catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }"
set "SAMUKA_EXIT=%errorlevel%"
if not "%SAMUKA_EXIT%"=="0" pause
exit /b %SAMUKA_EXIT%
::SAMUKA_PS
$ErrorActionPreference='Stop'
function Refresh-Path {
    $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User') + ';' + $env:Path
}
function Install-PackageId($id) {
    if (!(Get-Command winget.exe -ErrorAction SilentlyContinue)) { throw 'Instale o Instalador de Aplicativo da Microsoft Store e abra este CMD novamente.' }
    Write-Host "Instalando $id..."
    & winget.exe install --id $id --exact --source winget --accept-source-agreements --accept-package-agreements
    Refresh-Path
}
function Find-Python {
    $known = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'
    foreach ($exe in @('py.exe',$known,'python.exe')) {
        $app=Get-Command $exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if (!$app -or $app.Source -like '*\Microsoft\WindowsApps\python.exe') { continue }
        $flags=@()
        if ($exe -eq 'py.exe') { $flags=@('-3') }
        $actual = & $app.Source @flags -c 'import sys; print(sys.executable) if sys.version_info >= (3,9) else sys.exit(1)'
        if ($LASTEXITCODE -eq 0 -and $actual) { return $actual }
    }
}
$python=Find-Python
if (!$python) { Install-PackageId 'Python.Python.3.12'; $python=Find-Python }
if (!$python) { throw 'Python indisponivel. Feche a janela e abra este CMD novamente.' }
foreach ($pkg in ([ordered]@{'rclone.exe'='Rclone.Rclone';'ffmpeg.exe'='Gyan.FFmpeg';'ffprobe.exe'='Gyan.FFmpeg';'yt-dlp.exe'='yt-dlp.yt-dlp';'deno.exe'='DenoLand.Deno'}).GetEnumerator()) {
    if (!(Get-Command $pkg.Key -ErrorAction SilentlyContinue)) { Install-PackageId $pkg.Value }
    if (!(Get-Command $pkg.Key -ErrorAction SilentlyContinue)) { throw "Falta $($pkg.Key). Confira a instalacao acima e reabra este CMD." }
}
$remotes=@(& rclone.exe listremotes)
if ($LASTEXITCODE -ne 0) { throw 'Nao foi possivel ler a configuracao do rclone.' }
if ($remotes -notcontains 'samuka:') {
    & rclone.exe config create samuka drive scope drive
    if ($LASTEXITCODE -ne 0) { throw 'Autorizacao do Google interrompida. Abra o CMD para tentar novamente.' }
}
if (!(Test-Path (Join-Path $env:LOCALAPPDATA 'SamukaEstudio\fila.txt'))) {
    Start-Process 'https://samuka0001.github.io/samuka-drive-pro/samuka-estudio.html'
    Write-Host 'No Estudio, abra Configurar Windows e copie o codigo da fila.'
}
$env:PYTHONUTF8='1'
& $python -c "import os,pathlib,sys; sys.argv.append(os.environ.get('SAMUKA_MODE','')); s=pathlib.Path(os.environ['SAMUKA_LAUNCHER']).read_text(encoding='utf-8'); exec(compile(s.split(chr(10)+'::SAMUKA_PY'+chr(10),1)[1], 'samuka_worker.py', 'exec'))"
exit $LASTEXITCODE
::SAMUKA_PY
"""Fila privada do Samuka Estúdio. Executar uma instância por fila."""
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from uuid import UUID

REMOTE = "samuka:"
CONFIG = Path(os.environ.get("LOCALAPPDATA", Path.home())) / "SamukaEstudio"
ID = re.compile(r"[A-Za-z0-9_-]{1,160}")
PUBLIC_ERROR = "Confira a conexão, o espaço livre e a disponibilidade do vídeo. Detalhes no Windows."


def run(args):
    result = subprocess.run(args, capture_output=True, encoding="utf-8", errors="replace")
    if result.returncode:
        raise RuntimeError(result.stderr[-1500:] or "Ferramenta encerrou com erro.")
    return result.stdout


ERROS = [("Private video|unavailable|removed", "Vídeo indisponível ou privado."), ("Sign in|not a bot", "O YouTube pediu login. Atualize o yt-dlp e tente de novo."),
         ("No space left", "Sem espaço livre no disco."), ("Requested format|format is not available", "Qualidade indisponível para este vídeo.")]


def explain(text):
    return next((m for p, m in ERROS if re.search(p, text or "", re.I)), PUBLIC_ERROR)


def stream(args, on_tick):
    """Executa mostrando progresso; on_tick(pct, speed, eta) devolve True para cancelar."""
    p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace")
    last, tail, t0 = "", [], 0
    for line in p.stdout:
        tail = (tail + [line])[-15:]
        m = re.match(r"PROG\s+([\d.]+)%\s+(\S+)\s+(\S+)", line)
        if m and time.time() - t0 > 5:
            t0 = time.time()
            if on_tick(float(m[1]), m[2], m[3]):
                p.kill(); p.wait(); raise InterruptedError("cancelado")
    if p.wait():
        raise RuntimeError("".join(tail))


def drive(folder, *args):
    if not isinstance(folder, str) or not ID.fullmatch(folder):
        raise ValueError("Pasta inválida.")
    return run(["rclone", *map(str, args), "--drive-root-folder-id", folder])


def upload_video(queue, job, temp, dest, name, output, context=None):
    args = ["rclone", "copyto", str(output), REMOTE + name, "--drive-root-folder-id", dest,
            *(["--immutable"] if context is not None else []), "--stats", "8s", "--stats-log-level", "NOTICE", "--use-json-log"]
    with subprocess.Popen(args, stderr=subprocess.PIPE, encoding="utf-8", errors="replace") as proc:
        last_error = ""
        last_pct = -1
        try:
            for line in proc.stderr:
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if record.get("level") == "error":
                    last_error = record.get("msg", "")
                stats = record.get("stats") or {}
                total = stats.get("totalBytes") or 0
                if total > 0:
                    pct = min(99, int(100 * stats.get("bytes", 0) / total))
                    if pct != last_pct:
                        write(queue, job, {**(context or {}), "state":"Enviando ao Drive", "name":name, "pct":pct}, temp)
                        last_pct = pct
            if proc.wait():
                raise RuntimeError(last_error or "Falha no envio ao Drive.")
        finally:
            if proc.poll() is None:
                proc.kill()


def read(queue, name):
    return json.loads(drive(queue, "cat", REMOTE + name))


def write(queue, job, data, temp):
    path = temp / "status.json"
    data = {**data, "job": job, "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
    path.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    drive(queue, "copyto", path, REMOTE + "status-" + job + ".json", "--ignore-times")


def heartbeat(queue):
    while True:
        try:
            with tempfile.TemporaryDirectory(prefix="samuka-hb-") as d:
                f = Path(d) / "hb.json"
                f.write_text(json.dumps({"t": time.time(), "engine": ENGINE_STATUS}), encoding="utf-8")
                drive(queue, "copyto", f, REMOTE + "heartbeat.json", "--ignore-times")
        except Exception:
            pass
        time.sleep(20)


def cancelled(queue, job):
    return bool(drive(queue, "lsf", REMOTE, "--include", f"cancel-{job}.json").strip())


def hms(v):
    v = int(v)
    return f"{v//60:02d}m{v%60:02d}s"


def clip(source, output, start, end):
    duration = float(run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                          "-of", "csv=p=0", str(source)]).strip())
    if not all(isinstance(v, (int, float)) and math.isfinite(v) for v in (start, end)) or not 0 <= start < end <= duration + 0.05:
        raise ValueError("Intervalo de corte inválido.")
    base = ["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-ss", str(start), "-i", str(source),
            "-t", str(end-start), "-map", "0:v:0", "-map", "0:a:0?"]
    tail = ["-c:a", "aac", "-movflags", "+faststart", str(output)]
    if ENGINE_STATUS.get("qsv"):
        try:
            run(base + ["-vf", "format=nv12", "-c:v", "h264_qsv", "-global_quality", "23"] + tail)
            return
        except Exception:
            Path(output).unlink(missing_ok=True)
            print("Quick Sync indisponivel neste corte; usando CPU.", flush=True)
    run(base + ["-c:v", "libx264", "-preset", "veryfast", "-threads", "2", "-pix_fmt", "yuv420p"] + tail)


def process(queue, job, temp):
    data = read(queue, "job-" + job + ".json")
    dest = data["dest"]
    if not isinstance(dest, str) or not ID.fullmatch(dest) or dest == queue:
        raise ValueError("Pasta de destino inválida.")
    audio = data.get("q") == "audio"
    height = {"720": 720, "480": 480}.get(str(data.get("q")), 1080)
    output = temp / ("media.m4a" if audio else "media.mp4")
    extra = {}

    def tick(pct, speed, eta):
        write(queue, job, {"state": "Baixando", "pct": pct, "speed": speed, "eta": eta}, temp)
        return cancelled(queue, job)
    if data["type"] == "download":
        video = data["video"]
        if not re.fullmatch(r"[A-Za-z0-9_-]{11}", video):
            raise ValueError("Identificador do YouTube inválido.")
        write(queue, job, {"state": "Baixando", "pct": 0}, temp)
        fmt = ["-x", "--audio-format", "m4a", "-f", "ba[ext=m4a]/ba"] if audio else [
            "-f", f"bv[vcodec^=avc1][height<={height}]+ba[ext=m4a]/b[ext=mp4][vcodec^=avc1][height<={height}]/bv*[height<={height}]+ba/b",
            "--merge-output-format", "mp4"]
        sec = []
        ss, to = data.get("ss"), data.get("to")
        if ss is not None and to is not None:
            if not (isinstance(ss, (int, float)) and isinstance(to, (int, float)) and 0 <= ss < to):
                raise ValueError("Trecho inválido.")
            sec = ["--download-sections", f"*{ss}-{to}", "--force-keyframes-at-cuts"]
        stream(["yt-dlp", "--ignore-config", "--no-playlist", "--color", "never", "--newline", "--windows-filenames",
                "--progress-template", "download:PROG %(progress._percent_str)s %(progress._speed_str)s %(progress._eta_str)s",
                *fmt, *sec, "--write-info-json", "-o", str(temp / "media.%(ext)s"), "--", "https://www.youtube.com/watch?v=" + video], tick)
        if not audio and run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name",
                              "-of", "csv=p=0", str(output)]).strip() != "h264":
            fixed = temp / "h264.mp4"
            run(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-i", str(output), "-c:v", "libx264", "-preset", "veryfast",
                 "-pix_fmt", "yuv420p", "-c:a", "aac", str(fixed)])
            output = fixed
        title = json.loads((temp / "media.info.json").read_text(encoding="utf-8")).get("title") or video
        label = re.sub(r'[^\w .()-]', '', title)[:60].strip(' .') or video
        if sec:
            label += f" ({hms(ss)}-{hms(to)})"
    elif data["type"] == "cut":
        source_job = str(UUID(data["source"]))
        src = read(queue, "status-"+source_job+".json")
        if src.get("state") != "Pronto no Drive" or not re.fullmatch(r"[\w .()-]+\.mp4", src["name"]):
            raise ValueError("Vídeo original indisponível.")
        write(queue, job, {"state":"Preparando corte"}, temp)
        source = temp / "original.mp4"
        drive(src["dest"], "copyto", REMOTE+src["name"], source)
        clip(source, output, data["start"], data["end"])
        base = re.sub(r" \([0-9a-f-]{36}\)\.mp4$", "", src["name"])[:50]
        label = f"{base} corte {hms(data['start'])}-{hms(data['end'])}"
    else:
        raise ValueError("Tipo de pedido desconhecido.")
    name = f"{label} ({job}){output.suffix}"
    write(queue, job, {"state": "Enviando ao Drive", "name": name}, temp)
    upload_video(queue, job, temp, dest, name, output)
    item = {"ID": child_id(dest, name)}
    write(queue, job, {"state":"Pronto no Drive","file":item["ID"],"job":job,"dest":dest,"name":name,"audio":audio,**extra}, temp)


def cycle(queue, completed):
    items = json.loads(drive(queue, "lsjson", REMOTE, "--files-only"))
    names = {item["Name"] for item in items}
    for item in sorted(items, key=lambda entry: entry["ModTime"]):
        name = item["Name"]
        match = re.fullmatch(r"job-([a-f0-9-]{36})\.json", name)
        if not match:
            continue
        job = str(UUID(match[1]))
        if job in completed:
            continue
        if "status-"+job+".json" in names and read(queue, "status-"+job+".json").get("state") in {"Pronto no Drive", "Falhou", "Cancelado"}:
            completed.add(job)
            continue
        with legacy_work5(), tempfile.TemporaryDirectory(prefix="samuka-") as folder:
            temp = Path(folder)
            try:
                if "cancel-" + job + ".json" in names:
                    raise InterruptedError("cancelado")
                process(queue, job, temp)
            except InterruptedError:
                write(queue, job, {"state": "Cancelado"}, temp)
            except Exception as exc:
                print(str(exc), flush=True)
                write(queue, job, {"state":"Falhou","error":explain(str(exc))}, temp)
            completed.add(job)


ROOT = "1O1MaAt1e0vX1EaLbIbyvaVWDwlVgXM61"


def drive_id(item):
    value = item.get("ID") or item.get("OrigID")
    if not isinstance(value, str) or not ID.fullmatch(value):
        raise RuntimeError("Drive não retornou ID para: " + str(item.get("Name", "?")))
    return value


def child_id(parent, name, folder=False):
    items = json.loads(drive(parent, "lsjson", REMOTE, "--dirs-only" if folder else "--files-only"))
    matches = [x for x in items if x.get("Name") == name]
    if len(matches) != 1:
        raise RuntimeError("Esperava um único item no Drive: " + name)
    return drive_id(matches[0])


def cut_id(job, index):
    return f"{job}-{index:03d}"


def safe_name(value, fallback, limit=60):
    value = re.sub(r'[<>:"/\\|?*\x00-\x1f]', '-', str(value or ''))
    value = re.sub(r'\s+', ' ', value).strip(' .')[:limit].rstrip(' .') or fallback
    if re.fullmatch(r'(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?', value):
        value = '_' + value
    return value


def ensure_folder(parent, name):
    items = json.loads(drive(parent, "lsjson", REMOTE, "--dirs-only"))
    matches = [x for x in items if x.get("Name") == name]
    if not matches:
        drive(parent, "mkdir", REMOTE + name)
    return child_id(parent, name, True)


def production_path(data, job):
    return [safe_name(data.get("client"), "Sem cliente"),
            safe_name(data.get("project"), "Sem projeto"),
            safe_name(data.get("title"), "Video", 45) + " [" + data["videoId"] + "]",
            job]


def cut_name(video, job, index, cut, organized=False):
    if organized:
        return f"{index} - {safe_name(cut.get('title'), 'Corte', 90)}.mp4"
    return f"{video}-{cut_id(job, index)}.mp4"


def existing_cuts(items, video, job, cuts, organized=False):
    result = {}
    for i, c in enumerate(cuts, 1):
        name = cut_name(video, job, i, c, organized)
        matches = [x for x in items if x.get("Name") == name]
        if len(matches) > 1:
            raise ValueError("Arquivo duplicado no Drive: " + name)
        if matches:
            if matches[0].get("Size", 0) <= 0:
                raise ValueError("Arquivo vazio no Drive; revisão manual: " + name)
            result[name] = matches[0]
    return result


def studio_cycle():
    folders = json.loads(drive(ROOT, "lsjson", REMOTE, "--dirs-only"))
    queues = [drive_id(x) for x in folders if x["Name"] == "Fila de produção"]
    if not queues:
        return
    if len(queues) != 1:
        raise ValueError("Mais de uma fila de produção encontrada.")
    queue = queues[0]
    if not any(x["Name"] == "Cortes finalizados" for x in folders):
        drive(ROOT, "mkdir", REMOTE + "Cortes finalizados")
    root_dest = child_id(ROOT, "Cortes finalizados", True)
    items = json.loads(drive(queue, "lsjson", REMOTE, "--files-only"))
    names = {x["Name"] for x in items}
    for name in sorted(names):
        if not re.fullmatch(r"[a-f0-9-]{36}\.json", name):
            continue
        try:
            job = str(UUID(name[:-5]))
        except ValueError:
            continue
        archive_name = "archive-" + job + ".json"
        if archive_name in names:
            archive = read(queue, archive_name)
            if archive.get("jobId") != job or archive.get("archived") is not False:
                continue
        status_name = "status-" + job + ".json"
        retry_name = "retry-" + job + ".json"
        if status_name in names and read(queue, status_name).get("state") in {"Pronto no Drive", "Falhou", "Cancelado"}:
            if retry_name not in names or read(queue, status_name).get("state") != "Falhou":
                continue
            if read(queue, retry_name).get("jobId") != job:
                continue
            with tempfile.TemporaryDirectory() as d:
                write(queue, job, {"state":"Na fila"}, Path(d))
            drive(queue, "deletefile", REMOTE + retry_name)
        with legacy_work5(), tempfile.TemporaryDirectory(prefix="samuka-studio-") as d:
            temp = Path(d)
            i = 0
            cuts = []
            outputs = []
            try:
                data = read(queue, name)
                print("Processando pedido:", job, flush=True)
                video = data["videoId"]
                cuts = data["cuts"]
                if data.get("schema") != 1 or data.get("jobId") != job or not re.fullmatch(r"[A-Za-z0-9_-]{11}", video) or not isinstance(cuts, list) or not cuts or len(cuts)>100:
                    raise ValueError("Fila inválida")
                seen_intervals = set()
                for c in cuts:
                    if not all(type(c[k]) in (int,float) and math.isfinite(c[k]) for k in ("start","end")) or not 0 <= c["start"] < c["end"]:
                        raise ValueError("Intervalo inválido")
                    interval = (c["start"], c["end"])
                    if interval in seen_intervals:
                        raise ValueError("Intervalo duplicado")
                    seen_intervals.add(interval)
                if cancelled(queue, job):
                    raise InterruptedError()
                dest = root_dest
                organized = data.get("organizationVersion") == 1
                if organized:
                    for part in production_path(data, job):
                        dest = ensure_folder(dest, part)
                destination_items = json.loads(drive(dest,"lsjson",REMOTE,"--files-only"))
                # Older requests can have partial cuts with technical names. Keep those names
                # during a retry; new requests with titles use readable names in Drive.
                has_legacy_cut = any(x.get("Name") in {cut_name(video,job,k,c,False) for k,c in enumerate(cuts,1)} for x in destination_items)
                named = organized or (not has_legacy_cut and all(str(c.get("title") or "").strip() for c in cuts))
                existing = existing_cuts(destination_items, video, job, cuts, named)
                outputs = [{"file":drive_id(existing[n]),"name":n,"cutId":cut_id(job,k),"title":str(c.get("title","")),"start":c["start"],"end":c["end"]} for k,c in enumerate(cuts,1) for n in [cut_name(video,job,k,c,named)] if n in existing]
                pending = [(i,c) for i,c in enumerate(cuts,1) if cut_name(video,job,i,c,named) not in existing]
                if pending:
                    write(queue,job,{"state":"Baixando original","pct":0,"total":len(cuts),"done":len(cuts)-len(pending),"outputs":outputs},temp)
                    def tick(pct,speed,eta):
                        write(queue,job,{"state":"Baixando original","pct":pct,"speed":speed,"eta":eta,"total":len(cuts),"done":len(cuts)-len(pending),"outputs":outputs},temp)
                        return cancelled(queue,job)
                    stream(["yt-dlp","--ignore-config","--no-playlist","--newline","--color","never","--progress-template","download:PROG %(progress._percent_str)s %(progress._speed_str)s %(progress._eta_str)s","-f","bv*[height<=1080]+ba/b[height<=1080]","--merge-output-format","mp4","--remux-video","mp4","-o",str(temp / "original.%(ext)s"),"--","https://www.youtube.com/watch?v="+video],tick)
                for i,c in enumerate(cuts,1):
                    if cancelled(queue,job):
                        raise InterruptedError()
                    outname=cut_name(video,job,i,c,named)
                    if outname in existing:
                        continue
                    if outname not in existing:
                        print(f"Corte {i} de {len(cuts)}", flush=True)
                        write(queue,job,{"state":"Gerando corte","current":i,"total":len(cuts),"done":len(outputs),"outputs":outputs,"cutId":cut_id(job,i)},temp)
                        output=temp/outname
                        clip(temp/"original.mp4",output,c["start"],c["end"])
                        actual = float(run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(output)]).strip())
                        if not math.isfinite(actual) or abs(actual-(c["end"]-c["start"])) > 0.25:
                            raise ValueError(f"Corte {i}: duração real {actual:.3f}s difere do intervalo solicitado")
                        latest = existing_cuts(json.loads(drive(dest,"lsjson",REMOTE,"--files-only")),video,job,cuts,named)
                        if outname in latest:
                            raise ValueError("Arquivo apareceu durante processamento; tente novamente sem sobrescrever")
                        upload_video(queue,job,temp,dest,outname,output,{"current":i,"total":len(cuts),"done":len(outputs),"outputs":outputs,"cutId":cut_id(job,i)})
                        output.unlink()
                    item={"ID": child_id(dest, outname)}
                    outputs.append({"file":item["ID"],"name":outname,"cutId":cut_id(job,i),"title":str(c.get("title","")),"start":c["start"],"end":c["end"]})
                    write(queue,job,{"state":"Corte entregue","current":i,"total":len(cuts),"done":len(outputs),"outputs":outputs},temp)
                write(queue,job,{"state":"Pronto no Drive","job":job,"videoId":video,"dest":dest,"outputs":outputs,"pct":100,"total":len(cuts),"done":len(outputs)},temp)
                print("Produção finalizada:", len(outputs), "cortes. Aguardando novos pedidos...", flush=True)
            except InterruptedError:
                write(queue,job,{"state":"Cancelado"},temp)
            except Exception as exc:
                print("YouTube Studio:",exc,flush=True)
                write(queue,job,{"state":"Falhou","error":explain(str(exc)) if explain(str(exc)) != PUBLIC_ERROR else ("Corte " + str(i) + ": falha no processamento ou envio" if i else "Falha ao preparar ou baixar o pedido"),"current":i,"total":len(cuts),"done":len(outputs),"outputs":outputs,"failedCutId":cut_id(job,i) if i else None},temp)


# V2 foundation: real encoder probe, private local diagnostics, persistent queue schema.
import sqlite3


def engine_diagnostics():
    result = {"version": "2.0-rc1", "qsv": False, "cpu": False, "testedAt": time.time()}
    for encoder, key in [("h264_qsv", "qsv"), ("libx264", "cpu")]:
        try:
            with tempfile.TemporaryDirectory(prefix="samuka-test-") as d:
                out = Path(d) / "test.mp4"
                t = time.monotonic()
                cmd = ["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-t", "2", "-an", "-c:v", encoder, "-pix_fmt", "nv12" if key == "qsv" else "yuv420p", str(out)]
                if key == "cpu": cmd[cmd.index("-pix_fmt"):cmd.index("-pix_fmt")] = ["-preset", "veryfast", "-threads", "2"]
                r = subprocess.run(cmd, capture_output=True, timeout=30)
                if r.returncode == 0 and out.stat().st_size > 0:
                    check = subprocess.run(["ffmpeg", "-v", "error", "-i", str(out), "-f", "null", "-"], capture_output=True, timeout=20)
                    result[key] = check.returncode == 0
                    result[key + "Seconds"] = round(time.monotonic()-t, 3)
        except (OSError, subprocess.TimeoutExpired):
            pass
    result["preferredEncoder"] = "h264_qsv" if result["qsv"] else "libx264" if result["cpu"] else None
    return result


def preview_plan(source, suffix=None):
    info = json.loads(run(["ffprobe", "-v", "error", "-protocol_whitelist", "file,pipe", "-show_streams", "-show_format", "-of", "json", str(source)]))
    v = next((x for x in info["streams"] if x["codec_type"] == "video" and not x.get("disposition", {}).get("attached_pic")), None)
    if not v: raise ValueError("Arquivo sem video.")
    audio = next((x for x in info["streams"] if x["codec_type"] == "audio"), None)
    compatible = v.get("codec_name") == "h264" and v.get("pix_fmt") == "yuv420p" and int(v.get("width",0)) <= 1920 and int(v.get("height",0)) <= 1920
    if compatible and (not audio or audio.get("codec_name") == "aac"):
        return "direct" if (suffix or Path(source).suffix.lower()) == ".mp4" else "remux"
    return "audio" if compatible else "transcode"


def make_preview(source, output):
    source, output = Path(source), Path(output)
    if source.resolve() == output.resolve() or output.exists(): raise ValueError("Destino deve ser novo.")
    plan = preview_plan(source)
    if plan == "direct": return source, plan
    temp = output.with_name(output.stem + ".partial.mp4")
    base = ["ffmpeg", "-nostdin", "-v", "error", "-y", "-protocol_whitelist", "file,pipe", "-i", str(source), "-map", "0:V:0", "-map", "0:a:0?"]
    tail = ["-movflags", "+faststart", str(temp)]
    audio = ["-c:a", "copy"] if plan == "remux" else ["-c:a", "aac", "-b:a", "96k"]
    vf = "scale=720:720:force_original_aspect_ratio=decrease:force_divisible_by=2"
    try:
        if plan in ("remux", "audio"):
            run(base + ["-c:v", "copy"] + audio + tail)
        else:
            ok = False
            if ENGINE_STATUS.get("qsv"):
                try:
                    run(base + ["-vf", vf+",format=nv12", "-c:v", "h264_qsv", "-global_quality", "26"] + audio + tail)
                    ok = True
                except Exception: pass
            if not ok:
                run(base + ["-vf", vf, "-c:v", "libx264", "-preset", "veryfast", "-threads", "2", "-pix_fmt", "yuv420p", "-crf", "25"] + audio + tail)
        os.replace(temp, output)
        return output, plan
    finally:
        temp.unlink(missing_ok=True)


def init_engine():
    global ENGINE_STATUS
    CONFIG.mkdir(parents=True, exist_ok=True)
    with sqlite3.connect(CONFIG / "engine-v2.sqlite3", timeout=5) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("CREATE TABLE IF NOT EXISTS preview_jobs (id TEXT PRIMARY KEY, file_id TEXT NOT NULL, revision TEXT NOT NULL, priority INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT 'pending', updated REAL NOT NULL, UNIQUE(file_id, revision))")
    ENGINE_STATUS = engine_diagnostics()
    try:
        with tempfile.TemporaryDirectory(prefix="samuka-preview-test-") as d:
            src = Path(d) / "sample.mkv"
            run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=15", "-t", "1", "-c:v", "libx264", "-threads", "2", str(src)])
            out, mode = make_preview(src, Path(d) / "preview.mp4")
            ENGINE_STATUS["previewRemux"] = mode == "remux" and out.exists()
            print("Samuka Preview | Remux:", "OK" if ENGINE_STATUS["previewRemux"] else "falhou", flush=True)
    except Exception as exc:
        ENGINE_STATUS["previewRemux"] = False
        print("Teste Preview indisponivel:", exc, flush=True)
    dest = CONFIG / "engine-v2.json"
    tmp = dest.with_suffix(".tmp")
    tmp.write_text(json.dumps(ENGINE_STATUS), encoding="utf-8")
    os.replace(tmp, dest)
    print("Samuka V2 | Quick Sync:", "OK" if ENGINE_STATUS["qsv"] else "indisponivel", "| CPU:", "OK" if ENGINE_STATUS["cpu"] else "indisponivel", flush=True)


ENGINE_STATUS = {"version": "2.0-rc1", "qsv": False, "cpu": False}


# Integrated, process-scoped Windows performance manager.
def gpu_metrics5():
    binary = shutil.which('nvidia-smi')
    if not binary:
        return None, None
    try:
        output = subprocess.run([binary, '--query-gpu=utilization.gpu,temperature.gpu',
                                 '--format=csv,noheader,nounits'], capture_output=True, text=True,
                                timeout=4, check=True,
                                creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
        samples = [line.split(',') for line in output.stdout.splitlines()]
        def maximum(index):
            values = [int(sample[index].strip()) for sample in samples
                      if len(sample) > index and sample[index].strip().isdigit()]
            return max(values, default=None)
        return maximum(0), maximum(1)
    except (OSError, subprocess.SubprocessError):
        return None, None


def start_performance_manager():
    import ctypes as C
    from ctypes import wintypes as W
    k = C.WinDLL("kernel32", use_last_error=True)
    class Power(C.Structure):
        _fields_ = [("ACLineStatus", W.BYTE), ("BatteryFlag", W.BYTE), ("BatteryLifePercent", W.BYTE), ("SystemStatusFlag", W.BYTE), ("BatteryLifeTime", W.DWORD), ("BatteryFullLifeTime", W.DWORD)]
    class Memory(C.Structure):
        _fields_ = [("length", W.DWORD), ("load", W.DWORD)] + [(n, C.c_ulonglong) for n in ("total", "available", "page_total", "page_available", "virtual_total", "virtual_available", "extended")]
    k.GetSystemTimes.argtypes = [C.POINTER(W.FILETIME)] * 3
    k.GetSystemTimes.restype = W.BOOL
    k.GetCurrentProcess.restype = W.HANDLE
    k.GetPriorityClass.argtypes = [W.HANDLE]
    k.GetPriorityClass.restype = W.DWORD
    k.SetPriorityClass.argtypes = [W.HANDLE, W.DWORD]
    k.GetSystemPowerStatus.argtypes = [C.POINTER(Power)]
    k.GlobalMemoryStatusEx.argtypes = [C.POINTER(Memory)]
    handle = k.GetCurrentProcess()
    original = k.GetPriorityClass(handle)
    def monitor():
        previous = None
        last_cpu = None
        while True:
            try:
                power, mem = Power(), Memory()
                mem.length = C.sizeof(mem)
                valid = k.GetSystemPowerStatus(C.byref(power)) and k.GlobalMemoryStatusEx(C.byref(mem))
                cpu_load = None
                cpu_times = [W.FILETIME() for _ in range(3)]
                if k.GetSystemTimes(*(C.byref(value) for value in cpu_times)):
                    idle, kernel, user = [value.dwHighDateTime << 32 | value.dwLowDateTime for value in cpu_times]
                    current = (idle, kernel + user)
                    if last_cpu and current[1] > last_cpu[1]:
                        cpu_load = max(0, min(100, round(100 * (1 - (current[0] - last_cpu[0]) / (current[1] - last_cpu[1])))))
                    last_cpu = current
                gpu_load, temperature = gpu_metrics5()
                pressure = bool((valid and (mem.load >= 85 or mem.available < 768*1024**2))
                                or (cpu_load is not None and cpu_load >= 90)
                                or (gpu_load is not None and gpu_load >= 90)
                                or (temperature is not None and temperature >= 83))
                RESOURCE4.update(cpuPercent=cpu_load, ramPercent=mem.load if valid else None,
                                 acPower=bool(power.ACLineStatus) if valid and power.ACLineStatus in (0, 1) else None,
                                 pressure=pressure, gpuPercent=gpu_load, gpuTemperatureC=temperature)
                boost = bool(not pressure and valid and power.ACLineStatus == 1 and mem.load < 75 and mem.available >= 1024**3 and original == 0x20)
                target = 0x8000 if boost else original
                applied = bool(target and k.SetPriorityClass(handle, target))
                mode = "prioridade moderada" if boost and applied else "padrao"
                if mode != previous:
                    print("Samuka Performance |", mode, "| RAM:", str(mem.load)+"%" if valid else "indisponivel", flush=True)
                    previous = mode
            except Exception as exc:
                if original: k.SetPriorityClass(handle, original)
                print("Performance Manager indisponivel:", exc, flush=True)
                return
            time.sleep(30)
    threading.Thread(target=monitor, daemon=True, name="samuka-performance").start()


# Private preview service: loopback only, Tailscale Serve provides HTTPS.
import secrets
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs, urlencode, quote
from urllib.request import Request, urlopen
from urllib.error import HTTPError, URLError
from http.client import IncompleteRead

ORIGIN4 = 'https://samuka0001.github.io'
CACHE4 = CONFIG / 'preview-v4'
LOCK4 = threading.Lock()
ACTIVE4 = set()
PROGRESS4 = {}
LIMIT4 = 2 * 1024**3
RESOURCE4 = {'cpuPercent': None, 'ramPercent': None, 'acPower': None, 'pressure': False}


def db4():
    db = sqlite3.connect(CONFIG / 'engine-v2.sqlite3', timeout=10)
    db.execute('CREATE TABLE IF NOT EXISTS private_preview (id TEXT PRIMARY KEY, folder TEXT, name TEXT, revision TEXT, state TEXT, updated REAL)')
    return db


def state4(key, state):
    with db4() as db:
        db.execute('UPDATE private_preview SET state=?,updated=? WHERE id=?', (state,time.time(),key))


from contextlib import contextmanager

JOBS5 = {}
RUNNING5 = {}
CANCELLED5 = {}
LEASES5 = {}
PINS5 = {}
CONDITION5 = threading.Condition()
FOREGROUND_AT5 = time.monotonic()
LEGACY_BUSY5 = threading.Event()
CACHE_LIMIT5 = LIMIT4
WATCHDOG5 = 90


@contextmanager
def legacy_work5():
    LEGACY_BUSY5.set()
    try:
        yield
    finally:
        LEGACY_BUSY5.clear()


def schema5(db):
    db.execute('CREATE TABLE IF NOT EXISTS preview_device (digest TEXT PRIMARY KEY, account TEXT NOT NULL, expires REAL NOT NULL)')
    db.execute("""CREATE TABLE IF NOT EXISTS preview_policy
                  (id TEXT PRIMARY KEY, priority INTEGER NOT NULL, hits INTEGER NOT NULL DEFAULT 0,
                   accessed REAL NOT NULL)""")


def schedule5(key, fid, account, rev, access, speculative):
    global FOREGROUND_AT5
    with LOCK4:
        if speculative and (RESOURCE4['pressure'] or LEGACY_BUSY5.is_set()
                            or time.monotonic() - FOREGROUND_AT5 < 10 or ACTIVE4):
            return False
        if not speculative:
            FOREGROUND_AT5 = time.monotonic()
            for old, job in list(JOBS5.items()):
                if job[0] and old != key:
                    JOBS5.pop(old)
                    ACTIVE4.discard(old)
                    state4(old, 'cancelled')
            for old, speculative_run in RUNNING5.items():
                if speculative_run and old != key:
                    CANCELLED5[old].set()
        with db4() as db:
            schema5(db)
            db.execute("""INSERT INTO preview_policy VALUES (?,?,?,?)
                        ON CONFLICT(id) DO UPDATE SET priority=max(priority,excluded.priority),
                        hits=hits+excluded.hits,accessed=excluded.accessed""",
                       (key, int(not speculative), int(not speculative), time.time()))
            if (CACHE4/(key+'.mp4')).is_file():
                return True
            if key in RUNNING5:
                if not speculative:
                    RUNNING5[key] = False
                return not CANCELLED5[key].is_set()
            if len(ACTIVE4) >= 8 and key not in ACTIVE4:
                return False
            db.execute('INSERT OR REPLACE INTO private_preview VALUES (?,?,?,?,?,?)',
                       (key, fid, account, rev, 'queued', time.time()))
        JOBS5[key] = (speculative, time.time(), fid, rev, access)
        ACTIVE4.add(key)
    with CONDITION5:
        CONDITION5.notify_all()
    return True


def dispatcher5():
    while True:
        with LOCK4:
            available = [(job[0], job[1], key) for key, job in JOBS5.items()
                         if not job[0] or not RESOURCE4['pressure'] and not LEGACY_BUSY5.is_set()]
            if available:
                key = min(available)[2]
                speculative, _, fid, rev, access = JOBS5.pop(key)
                RUNNING5[key] = speculative
                CANCELLED5[key] = threading.Event()
        if not available:
            with CONDITION5:
                CONDITION5.wait(1)
            continue
        work4(key, fid, rev, access)


def checkpoint5(key):
    event = CANCELLED5.get(key)
    if event and (event.is_set() or RUNNING5.get(key) and
                  (RESOURCE4['pressure'] or LEGACY_BUSY5.is_set())):
        raise InterruptedError('Prévia secundária cancelada')


@contextmanager
def pin5(key):
    with LOCK4:
        PINS5[key] = PINS5.get(key, 0) + 1
    try:
        yield
    finally:
        with LOCK4:
            PINS5[key] -= 1
            if not PINS5[key]:
                del PINS5[key]


def cache_entries5():
    for path in CACHE4.iterdir():
        match = re.fullmatch(r'([a-f0-9]{64})\.(mp4|hls|partial\.mp4|source)', path.name)
        if not match:
            continue
        try:
            size = (sum(item.stat().st_size for item in path.rglob('*') if item.is_file())
                    if path.is_dir() else path.stat().st_size)
            yield path, match[1], size, path.stat().st_mtime
        except OSError:
            continue


def clean4(reserve=0):
    with LOCK4:
        now = time.time()
        with db4() as db:
            schema5(db)
            history = {row[0]: row[1:] for row in db.execute('SELECT id,hits,accessed FROM preview_policy')}
        entries = list(cache_entries5())
        total = sum(entry[2] for entry in entries)
        for path, key, size, used in sorted(entries, key=lambda e: (
                history.get(e[1], (0, e[3]))[1] + min(20, history.get(e[1], (0, 0))[0]) * 1800)):
            if key in ACTIVE4 or key in PINS5 or LEASES5.get(key, 0) > now:
                continue
            if path.suffix == '.source' and now - used < 86400:
                continue
            obsolete = path.suffix == '.hls' or path.name.endswith('.partial.mp4')
            if not obsolete and total + reserve <= CACHE_LIMIT5 and now - used < 86400:
                continue
            try:
                if path.is_dir():
                    shutil.rmtree(path)
                else:
                    path.unlink()
                total -= size
                if path.suffix == '.mp4' and not path.name.endswith('.partial.mp4'):
                    state4(key, 'expired')
            except OSError:
                pass
        return total + reserve <= CACHE_LIMIT5


def checked_process5(args, key, on_progress=None):
    """Poll independent of FFmpeg output so silent hangs can be terminated."""
    import queue
    lines = queue.SimpleQueue()
    with tempfile.TemporaryFile() as errors:
        with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=errors, text=True) as proc:
            def read():
                for line in proc.stdout:
                    lines.put(line)
            reader = threading.Thread(target=read, daemon=True)
            reader.start()
            last_progress = time.monotonic()
            quota_check = 0
            try:
                while proc.poll() is None or reader.is_alive() or not lines.empty():
                    checkpoint5(key)
                    now = time.monotonic()
                    if now - last_progress > WATCHDOG5:
                        raise TimeoutError('FFmpeg sem progresso')
                    if now >= quota_check:
                        if not clean_limit5(key):
                            raise OSError('Limite do cache atingido')
                        quota_check = now + .35
                    try:
                        line = lines.get(timeout=.35)
                        if on_progress and on_progress(line):
                            last_progress = time.monotonic()
                    except queue.Empty:
                        pass
                return proc.wait()
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                reader.join(timeout=2)


def clean_limit5(key):
    # The single preview dispatcher is the only writer. Check the live volume,
    # including partial originals and HLS segments, before allowing more work.
    return sum(entry[2] for entry in cache_entries5()) <= CACHE_LIMIT5 or clean4()


def google4(path, access, params=None, extra_headers=None):
    headers = {'Authorization': 'Bearer ' + access}
    headers.update(extra_headers or {})
    return urlopen(Request('https://www.googleapis.com/drive/v3/' + path + '?' +
                           urlencode(params or {}), headers=headers), timeout=20)

def identity4(access):
    with google4('about',access,{'fields':'user(permissionId)'}) as r:
        return json.load(r)['user']['permissionId']

def metadata4(fid,access):
    with google4('files/'+quote(fid,safe=''),access,{'fields':'id,name,version,size,mimeType,trashed,capabilities(canDownload)','supportsAllDrives':'true'}) as r:
        return json.load(r)

def hls_dir4(key):
    return CACHE4 / (key + '.hls')


def stream_preview4(src, dest, key, suffix=None):
    plan = preview_plan(src, suffix)
    if plan == 'direct':
        os.replace(src, dest)
        return
    duration_text = run(['ffprobe', '-v', 'error', '-protocol_whitelist', 'file,pipe', '-show_entries', 'format=duration',
                         '-of', 'default=nw=1:nk=1', str(src)]).strip()
    try:
        duration = float(duration_text)
    except ValueError:
        duration = 0
    video_filter = 'scale=720:720:force_original_aspect_ratio=decrease:force_divisible_by=2'
    cpu = ['-vf', video_filter, '-c:v', 'libx264', '-preset', 'veryfast',
           '-threads', '2', '-pix_fmt', 'yuv420p', '-crf', '25']
    qsv = ['-vf', video_filter + ',format=nv12', '-c:v', 'h264_qsv', '-global_quality', '26']
    encoders = []
    if plan in ('audio', 'remux'):
        encoders.append(('Copy', ['-c:v', 'copy']))
    elif ENGINE_STATUS.get('qsv'):
        encoders.append(('Intel Quick Sync', qsv))
    encoders.append(('CPU', cpu))
    directory = hls_dir4(key)
    temporary_mp4 = dest.with_suffix('.partial.mp4')
    directory.mkdir(exist_ok=True)
    try:
        for label, video in encoders:
            attempt = secrets.token_hex(8)
            output = directory / attempt
            output.mkdir()
            audio = ['-c:a', 'copy'] if plan == 'remux' and label == 'Copy' else ['-c:a', 'aac', '-b:a', '96k']
            keyframes = [] if label == 'Copy' else ['-force_key_frames', 'expr:gte(t,n_forced*2)']
            args = ['ffmpeg', '-nostdin', '-v', 'error', '-progress', 'pipe:1',
                    '-protocol_whitelist', 'file,pipe', '-i', str(src), '-map', '0:V:0', '-map', '0:a:0?'] + video + audio + keyframes
            args += ['-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'event',
                     '-hls_flags', 'temp_file', '-hls_segment_filename', str(output / 'segment%06d.ts'),
                     str(output / 'index.m3u8')]
            PROGRESS4[key] = {'phase': 'encode', 'pct': None, 'encoder': label, 'attempt': attempt}
            def update(line):
                field, _, value = line.strip().partition('=')
                if field != 'out_time_us' or not value.lstrip('-').isdigit():
                    return False
                pct = None
                if math.isfinite(duration) and duration > 0:
                    pct = min(99, max(0, int(int(value) / 10000 / duration)))
                PROGRESS4[key] = {'phase': 'encode', 'pct': pct, 'encoder': label, 'attempt': attempt}
                return True
            code = checked_process5(args, key, update)
            if code:
                continue
            try:
                run(['ffmpeg', '-nostdin', '-v', 'error', '-y', '-protocol_whitelist', 'file,pipe', '-i', str(output / 'index.m3u8'),
                     '-map', '0:V:0', '-map', '0:a:0?', '-c', 'copy',
                     '-movflags', '+faststart', str(temporary_mp4)])
                os.replace(temporary_mp4, dest)
                return
            except RuntimeError:
                temporary_mp4.unlink(missing_ok=True)
        # Preserve the established MP4 path for inputs unsuitable for HLS.
        make_preview(src, dest)
    finally:
        temporary_mp4.unlink(missing_ok=True)


def progress4(key):
    state = PROGRESS4.get(key, {}).copy()
    attempt = state.pop('attempt', None)
    if attempt and (hls_dir4(key) / attempt / ('master.m3u8' if state.get('master') else 'index.m3u8')).is_file():
        state['stream'] = attempt
    return state


def download_preview4(src, fid, rev, access, size, key):
    media = 'files/' + quote(fid, safe='')
    params = {'alt': 'media', 'supportsAllDrives': 'true'}
    total = src.stat().st_size if src.exists() else 0
    if total > size:
        src.unlink()
        total = 0
    if total == size:
        if str(metadata4(fid,access).get('version')) != rev:
            raise ValueError('Arquivo alterado')
        return
    for attempt in range(3):
        try:
            headers = {'Range': f'bytes={total}-'} if total else {}
            with google4(media, access, params, headers) as response:
                if total and response.status == 200:
                    # Range can be ignored by an upstream proxy; overwrite from zero.
                    total = 0
                if response.status == 206:
                    expected = f'bytes {total}-{size - 1}/{size}'
                    if response.headers.get('Content-Range') != expected:
                        raise ValueError('Faixa inesperada no download')
                with src.open('ab' if total else 'wb') as out:
                    while True:
                        checkpoint5(key)
                        chunk = response.read(1024 * 1024)
                        if not chunk:
                            break
                        total += len(chunk)
                        if total > size:
                            raise ValueError('Tamanho do original mudou')
                        out.write(chunk)
                        if not clean_limit5(key):
                            raise OSError('Cache cheio')
                        PROGRESS4[key] = {'phase': 'download', 'pct': int(total * 100 / size)}
            if total != size:
                raise IncompleteRead(b'', size - total)
            if str(metadata4(fid, access).get('version')) != rev:
                raise ValueError('Arquivo alterado')
            return
        except HTTPError as error:
            if error.code not in (408, 429, 500, 502, 503, 504) or attempt == 2:
                raise
        except (URLError, TimeoutError, ConnectionError, IncompleteRead):
            if attempt == 2:
                raise
        time.sleep(2 ** (attempt + 1))



@contextmanager
def drive_input5(fid, access, size, key):
    media = 'files/' + quote(fid, safe='')
    params = {'alt': 'media', 'supportsAllDrives': 'true'}
    nonce = secrets.token_urlsafe(32)
    byte_ranges = []
    with google4(media, access, params, {'Range': 'bytes=0-0'}) as upstream:
        if upstream.status != 206 or upstream.headers.get('Content-Range') != f'bytes 0-0/{size}':
            raise ValueError('Drive sem HTTP Range')
        etag = upstream.headers.get('ETag')

    def record(start, end):
        ranges = sorted([*byte_ranges, (start, end)])
        byte_ranges.clear()
        for left, right in ranges:
            if byte_ranges and left <= byte_ranges[-1][1]:
                byte_ranges[-1] = (byte_ranges[-1][0], max(byte_ranges[-1][1], right))
            else:
                byte_ranges.append((left, right))
        return sum(right - left for left, right in byte_ranges)

    guard = threading.Lock()
    class Source(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if not hmac.compare_digest(self.path, '/' + nonce):
                return self.send_error(404)
            match = re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers.get('Range', 'bytes=0-'))
            if not match:
                return self.send_error(416)
            start = int(match[1])
            end = min(int(match[2]), size - 1) if match[2] else size - 1
            if end < start:
                return self.send_error(416)
            request_headers = {'Range': f'bytes={start}-{end}'}
            if etag:
                request_headers['If-Match'] = etag
            span = f'bytes {start}-{end}/{size}'
            sent_headers = False
            try:
                checkpoint5(key)
                with google4(media, access, params, request_headers) as upstream:
                    if upstream.status != 206 or upstream.headers.get('Content-Range') != span:
                        return self.send_error(502)
                    if etag and upstream.headers.get('ETag', etag) != etag:
                        return self.send_error(412)
                    self.send_response(206)
                    self.send_header('Accept-Ranges', 'bytes')
                    self.send_header('Content-Range', span)
                    self.send_header('Content-Length', str(end - start + 1))
                    self.end_headers()
                    sent_headers = True
                    offset = start
                    while offset <= end:
                        checkpoint5(key)
                        chunk = upstream.read(min(256 * 1024, end - offset + 1))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        with guard:
                            downloaded = record(offset, offset + len(chunk))
                            snapshot = PROGRESS4.get(key)
                            if snapshot is not None:
                                snapshot['downloadPct'] = int(downloaded * 100 / size)
                        offset += len(chunk)
            except (BrokenPipeError, ConnectionResetError, InterruptedError):
                pass
            except (OSError, IncompleteRead):
                if not sent_headers:
                    self.send_error(502)

    server = ThreadingHTTPServer(('127.0.0.1', 0), Source)
    worker = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': .1}, daemon=True)
    worker.start()
    try:
        yield f'http://127.0.0.1:{server.server_port}/{nonce}'
    finally:
        server.shutdown()
        server.server_close()
        worker.join()


def progressive5(key, fid, rev, access, meta, dest):
    """Render aligned variants from a read-only, seekable source."""
    output = hls_dir4(key) / secrets.token_hex(8)
    output.mkdir(parents=True)
    finished = False
    partial = dest.with_suffix('.partial.mp4')
    try:
        demuxer = 'matroska' if Path(meta['name']).suffix.lower() in ('.mkv','.webm') else 'mov'
        input_options = ['-protocol_whitelist', 'http,tcp', '-f', demuxer]
        with drive_input5(fid, access, int(meta['size']), key) as source:
            info = subprocess.run(['ffprobe', '-v', 'error', *input_options, '-show_streams', '-show_format',
                                   '-of', 'json', source], capture_output=True, timeout=25, check=True)
            streams = json.loads(info.stdout)
            video = next((item for item in streams['streams'] if item['codec_type'] == 'video'
                          and not item.get('disposition', {}).get('attached_pic')), None)
            if not video:
                return False
            # Keep RC4's fast direct-play path for compatible MP4.
            if (Path(meta['name']).suffix.lower() == '.mp4' and video.get('codec_name') == 'h264'
                    and video.get('pix_fmt') == 'yuv420p'):
                return False
            audio = any(item['codec_type'] == 'audio' for item in streams['streams'])
            try:
                duration = float(streams.get('format', {}).get('duration', 'nan'))
            except ValueError:
                duration = math.nan
            PROGRESS4[key] = {'phase': 'progressive', 'encoder': 'CPU', 'attempt': output.name,
                              'pct': None, 'downloadPct': 0, 'master': True}
            args = ['ffmpeg', '-nostdin', '-v', 'error', '-progress', 'pipe:1',
                    '-filter_complex_threads', '1', *input_options, '-i', source, '-map', '0:V:0']
            if audio:
                args += ['-map', '0:a:0']
            args += ['-map', '0:V:0']
            if audio:
                args += ['-map', '0:a:0', '-c:a', 'aac', '-b:a:0', '96k', '-b:a:1', '64k']
            args += ['-c:v', 'libx264', '-preset', 'veryfast', '-threads:v:0', '2', '-threads:v:1', '1',
                     '-pix_fmt', 'yuv420p', '-b:v:0', '1600k', '-maxrate:v:0', '1850k', '-bufsize:v:0', '3200k',
                     '-b:v:1', '420k', '-maxrate:v:1', '500k', '-bufsize:v:1', '840k',
                     '-filter:v:0', 'scale=960:540:force_original_aspect_ratio=decrease:force_divisible_by=2',
                     '-filter:v:1', 'scale=480:270:force_original_aspect_ratio=decrease:force_divisible_by=2',
                     '-force_key_frames:v:0', 'expr:gte(t,n_forced*2)',
                     '-force_key_frames:v:1', 'expr:gte(t,n_forced*2)',
                     '-sc_threshold', '0', '-f', 'hls', '-hls_time', '2',
                     '-hls_playlist_type', 'event', '-hls_flags', 'temp_file+independent_segments',
                     '-master_pl_name', 'master.m3u8', '-var_stream_map',
                     'v:0,a:0 v:1,a:1' if audio else 'v:0 v:1',
                     '-hls_segment_filename', str(output/'v%vsegment%06d.ts'), str(output/'v%v.m3u8')]
            def update(line):
                field, _, value = line.strip().partition('=')
                if field != 'out_time_us' or not value.lstrip('-').isdigit():
                    return False
                if math.isfinite(duration) and duration > 0:
                    PROGRESS4[key]['pct'] = max(0, min(99, int(int(value) / 10000 / duration)))
                return True
            if checked_process5(args, key, update) or str(metadata4(fid, access).get('version')) != rev:
                return False
        if checked_process5(['ffmpeg', '-nostdin', '-v', 'error', '-y', '-protocol_whitelist', 'file,pipe', '-i', str(output/'v0.m3u8'),
                             '-c', 'copy', '-movflags', '+faststart', str(partial)], key):
            return False
        os.replace(partial, dest)
        finished = True
        return True
    except (OSError, ValueError, subprocess.SubprocessError):
        checkpoint5(key)
        return False
    finally:
        partial.unlink(missing_ok=True)
        if not finished:
            with LOCK4:
                PROGRESS4.pop(key, None)


def work4(key, fid, rev, access):
    partial = CACHE4 / (key + '.source')
    dest = CACHE4 / (key + '.mp4')
    result = 'failed'
    try:
        state4(key, 'processing')
        PROGRESS4[key] = {'phase': 'download', 'pct': 0}
        meta = metadata4(fid, access)
        if (str(meta.get('version')) != rev or meta.get('trashed')
                or not meta.get('capabilities', {}).get('canDownload')
                or not meta.get('mimeType', '').startswith('video/')):
            raise ValueError('Arquivo indisponível')
        size = int(meta['size'])
        if not 0 < size < CACHE_LIMIT5 or not clean4() or shutil.disk_usage(CACHE4).free < size + 256 * 1024**2:
            raise OSError('Espaço insuficiente para prévia')
        suffix = Path(meta['name']).suffix.lower()
        if (suffix in ('.mp4', '.mov', '.mkv', '.webm', '.m4v') and not partial.exists()
                and not RESOURCE4['pressure'] and not LEGACY_BUSY5.is_set()):
            if progressive5(key, fid, rev, access, meta, dest):
                result = 'ready'
                return
        checkpoint5(key)
        if not clean4(max(0, size - (partial.stat().st_size if partial.exists() else 0))):
            raise OSError('Cache cheio')
        download_preview4(partial, fid, rev, access, size, key)
        checkpoint5(key)
        PROGRESS4[key] = {'phase': 'encode', 'pct': None}
        stream_preview4(partial, dest, key, suffix)
        result = 'ready'
    except InterruptedError:
        result = 'cancelled'
    except (URLError, TimeoutError, ConnectionError, IncompleteRead):
        result = 'interrupted'
    except Exception:
        partial.unlink(missing_ok=True)
    finally:
        if result in ('ready', 'cancelled'):
            partial.unlink(missing_ok=True)
        with LOCK4:
            state4(key, result)
            ACTIVE4.discard(key)
            RUNNING5.pop(key, None)
            CANCELLED5.pop(key, None)
            PROGRESS4.pop(key, None)
        with CONDITION5:
            CONDITION5.notify_all()
        clean4()


def start_private4():
    CACHE4.mkdir(exist_ok=True)
    tokenfile=CONFIG/'preview-key.txt'
    if not tokenfile.exists(): tokenfile.write_text(secrets.token_urlsafe(32),encoding='ascii')
    token=tokenfile.read_text().strip()
    if len(token)<32: raise ValueError('Chave privada invalida')
    with db4() as db:
        db.execute("UPDATE private_preview SET state='interrupted' WHERE state IN ('queued','processing')")
    for partial in CACHE4.glob('*.partial.mp4'):
        if re.fullmatch(r'[a-f0-9]{64}\.partial\.mp4',partial.name):
            partial.unlink(missing_ok=True)
    clean4()
    threading.Thread(target=dispatcher5, daemon=True, name='samuka-preview').start()
    def maintain_cache():
        while True:
            time.sleep(300)
            clean4()
    threading.Thread(target=maintain_cache,daemon=True,name='samuka-cache').start()
    tickets = {}
    permissions = {}
    ticket_lock = threading.Lock()
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def headers4(self,status,kind='application/json',length=0,extra=()):
            self.send_response(status); self.send_header('Content-Type',kind); self.send_header('Content-Length',str(length)); self.send_header('Cache-Control','no-store'); self.send_header('Referrer-Policy','no-referrer')
            if self.headers.get('Origin')==ORIGIN4:
                self.send_header('Access-Control-Allow-Origin',ORIGIN4); self.send_header('Vary','Origin'); self.send_header('Access-Control-Allow-Headers','Authorization, Content-Type, Range'); self.send_header('Access-Control-Allow-Methods','GET, HEAD, POST, OPTIONS'); self.send_header('Access-Control-Expose-Headers','Content-Range, Accept-Ranges')
                self.send_header('Access-Control-Allow-Private-Network','true')
            for k,v in extra: self.send_header(k,v)
            self.end_headers()
        def reply(self,status,data):
            b=json.dumps(data).encode()
            self.headers4(status,length=len(b))
            if self.command != 'HEAD': self.wfile.write(b)
        def allowed(self):
            value = self.headers.get('Authorization','')
            if self.path == '/pair' and hmac.compare_digest(value.encode(), ('Bearer ' + token).encode()):
                return True
            if not re.fullmatch(r'Bearer [A-Za-z0-9_-]{43}',value):
                self.reply(401,{'error':'unauthorized'})
                return False
            self.device = hashlib.sha256(value[7:].encode()).hexdigest()
            with db4() as db:
                row=db.execute('SELECT account FROM preview_device WHERE digest=? AND expires>?',
                               (self.device,time.time())).fetchone()
            if not row:
                self.reply(401,{'error':'unauthorized'})
                return False
            self.account = row[0]
            return True
        def do_OPTIONS(self): self.headers4(204 if self.headers.get('Origin')==ORIGIN4 else 403)
        def do_POST(self):
            if not self.allowed(): return
            if self.path == '/revoke':
                with db4() as db:
                    db.execute('DELETE FROM preview_device WHERE digest=?',(self.device,))
                with ticket_lock:
                    for item, grant in list(tickets.items()):
                        if grant[3] == self.device:
                            del tickets[item]
                    for item in [item for item in permissions if item[0] == self.device]:
                        del permissions[item]
                return self.reply(200,{'revoked':True})
            if self.path=='/ticket':
                try:
                    n=int(self.headers.get('Content-Length','0'))
                    if not 0<n<=8192: raise ValueError()
                    body=json.loads(self.rfile.read(n))
                    key=body['id']
                    if not isinstance(key,str) or not re.fullmatch(r'[a-f0-9]{64}',key): raise ValueError()
                    snapshot=progress4(key)
                    attempt=snapshot.get('stream') if body.get('hls') else None
                    if not attempt and not (CACHE4/(key+'.mp4')).is_file(): raise ValueError()
                    with ticket_lock:
                        now=time.time()
                        if permissions.get((self.device,key),0) <= now:
                            return self.reply(403,{'error':'preview_authorization_required'})
                        with db4() as db:
                            if not db.execute('SELECT 1 FROM preview_device WHERE digest=? AND expires>?',
                                              (self.device,now)).fetchone():
                                return self.reply(401,{'error':'unauthorized'})
                        for k in list(tickets):
                            if tickets[k][1]<now: del tickets[k]
                        if len(tickets)>=128: return self.reply(429,{})
                        ticket=secrets.token_urlsafe(32); tickets[ticket]=(key,now+7200,attempt,self.device)
                        with LOCK4:
                            LEASES5[key] = now + 7200
                    if attempt:
                        os.utime(hls_dir4(key),None)
                        playlist = 'master.m3u8' if snapshot.get('master') else 'index.m3u8'
                        return self.reply(200,{'path':f'/hls/{ticket}/{key}/{attempt}/{playlist}','type':'application/vnd.apple.mpegurl'})
                    os.utime(CACHE4/(key+'.mp4'),None)
                    return self.reply(200,{'path':'/media/'+key+'?ticket='+ticket,'type':'video/mp4'})
                except (ValueError,KeyError,TypeError,OSError): return self.reply(400,{})
            if self.path not in ('/pair','/preview','/resume'): return self.reply(404,{})
            try:
                n=int(self.headers.get('Content-Length','0'))
                if not 0<n<=8192: raise ValueError()
                x=json.loads(self.rfile.read(n)); access=x['access']
                if not isinstance(access,str) or not 10<len(access)<4096: raise ValueError()
                account=identity4(access)
                binding=CONFIG/'preview-account.txt'
                with LOCK4:
                    if self.path=='/pair' and not binding.exists(): binding.write_text(account,encoding='utf-8')
                    if not binding.exists() or binding.read_text().strip()!=account: return self.reply(403,{'error':'account_mismatch'})
                if self.path=='/pair':
                    if not hmac.compare_digest(self.headers.get('Authorization','').encode(),('Bearer '+token).encode()):
                        return self.reply(403,{'error':'pairing_key_required'})
                    device = secrets.token_urlsafe(32)
                    with db4() as db:
                        schema5(db)
                        db.execute('DELETE FROM preview_device WHERE expires<=?',(time.time(),))
                        db.execute('INSERT INTO preview_device VALUES (?,?,?)',
                                   (hashlib.sha256(device.encode()).hexdigest(),account,time.time()+30*86400))
                    return self.reply(200,{'account':account,'device':device})
                if self.account != account:
                    return self.reply(403,{'error':'account_mismatch'})
                if self.path == '/resume':
                    with db4() as db:
                        pending = db.execute('''SELECT p.folder,p.revision FROM private_preview p
                                                JOIN preview_policy q ON q.id=p.id
                                                WHERE p.name=? AND p.state='interrupted' AND q.priority=1
                                                ORDER BY p.updated DESC LIMIT 8''',(account,)).fetchall()
                    return self.reply(200,{'pending':pending})
                fid,rev=x['fileId'],x['revision']
                if not ID.fullmatch(fid) or not isinstance(rev,str) or not rev.isdigit(): raise ValueError()
                meta=metadata4(fid,access)
                if str(meta.get('version'))!=rev or meta.get('trashed') or not meta.get('capabilities',{}).get('canDownload') or not meta.get('mimeType','').startswith('video/'): return self.reply(403,{'error':'file_access'})
                key=hashlib.sha256(json.dumps([account,fid,rev]).encode()).hexdigest()
                if not schedule5(key, fid, account, rev, access, x.get('speculative') is True):
                    return self.reply(429,{'error':'queue_busy'})
                if not x.get('speculative'):
                    with ticket_lock:
                        now = time.time()
                        for permission, expires in list(permissions.items()):
                            if expires <= now:
                                del permissions[permission]
                        permissions[(self.device,key)] = now + 300
                if (CACHE4/(key+'.mp4')).exists():
                    return self.reply(200,{'id':key,'state':'ready'})
                self.reply(202,{'id':key,'state':'queued'})
            except Exception: self.reply(400,{'error':'invalid_request_or_google_access'})
        def do_HEAD(self): self.do_GET()
        def do_GET(self):
            parsed=urlsplit(self.path)
            hls=re.fullmatch(r'/hls/([A-Za-z0-9_-]{43})/([a-f0-9]{64})/([a-f0-9]{16})/(index\.m3u8|master\.m3u8|v[01]\.m3u8|(?:v[01])?segment[0-9]{6,}\.ts)',parsed.path)
            if hls:
                ticket,key,attempt,name=hls.groups()
                with ticket_lock:
                    grant=tickets.get(ticket)
                if not grant or grant[0]!=key or grant[1]<=time.time() or grant[2]!=attempt:
                    return self.reply(401,{'error':'unauthorized'})
                path=hls_dir4(key)/attempt/name
                try:
                    source=path.open('rb')
                except OSError:
                    return self.reply(404,{})
                kind='application/vnd.apple.mpegurl' if name.endswith('.m3u8') else 'video/mp2t'
                with source, pin5(key):
                    self.headers4(200,kind,os.fstat(source.fileno()).st_size)
                    if self.command == 'HEAD': return
                    try:
                        shutil.copyfileobj(source,self.wfile,length=256*1024)
                    except (BrokenPipeError,ConnectionResetError):
                        pass
                return
            ticket=parse_qs(parsed.query).get('ticket',[''])[0]
            with ticket_lock: grant=tickets.get(ticket)
            media_match=re.fullmatch(r'/media/([a-f0-9]{64})',parsed.path)
            if media_match:
                if not (grant and grant[0]==media_match[1] and grant[1]>time.time() and grant[2] is None):
                    return self.reply(401,{'error':'unauthorized'})
            elif not self.allowed():
                return
            if parsed.path == '/queue':
                with db4() as db:
                    rows = db.execute('''SELECT state, count(*) FROM private_preview WHERE name=?
                                         GROUP BY state''',(self.account,)).fetchall()
                return self.reply(200,{'states':dict(rows)})
            if self.path=='/health' : return self.reply(200,{'version':'2.0-rc5','engine':ENGINE_STATUS,'resources':RESOURCE4.copy()})
            m=re.fullmatch(r'/(status|media)/([a-f0-9]{64})',parsed.path)
            if not m: return self.reply(404,{})
            kind,key=m.groups(); p=CACHE4/(key+'.mp4')
            if kind=='status':
                with ticket_lock:
                    if permissions.get((self.device,key),0) <= time.time():
                        return self.reply(403,{'error':'preview_authorization_required'})
                    permissions[(self.device,key)] = time.time() + 300
                def snapshot():
                    if key in RUNNING5:
                        state = 'processing'
                    elif key in JOBS5:
                        state = 'queued'
                    else:
                        with db4() as db:
                            row = db.execute('SELECT state FROM private_preview WHERE id=?',(key,)).fetchone()
                        state = row[0] if row else 'missing'
                    return {'state':'ready' if p.exists() else state,**progress4(key)}
                current = snapshot()
                since = parse_qs(parsed.query).get('since', [''])[0]
                def version(value):
                    return hashlib.sha256(json.dumps(value,sort_keys=True).encode()).hexdigest()[:16]
                if self.command != 'HEAD' and since == version(current) and current['state'] in ('queued','processing'):
                    deadline = time.monotonic() + 8
                    with CONDITION5:
                        while since == version(current) and time.monotonic() < deadline:
                            CONDITION5.wait(.55)
                            current = snapshot()
                return self.reply(200,{**current,'version':version(current)})
            try: f=p.open('rb')
            except OSError: return self.reply(404,{})
            with f, pin5(key):
                size=os.fstat(f.fileno()).st_size; start,end=0,size-1; status=200; extra=[('Accept-Ranges','bytes')]
                r=self.headers.get('Range')
                if r:
                    match=re.fullmatch(r'bytes=(\d+)-(\d*)',r)
                    if not match:
                        suffix=re.fullmatch(r'bytes=-(\d+)',r)
                        if not suffix or int(suffix[1])<=0: return self.headers4(416,extra=[('Content-Range',f'bytes */{size}')])
                        start=max(0,size-int(suffix[1]))
                    else:
                        start=int(match[1]); end=min(int(match[2]),end) if match[2] else end
                    if start>end: return self.headers4(416,extra=[('Content-Range',f'bytes */{size}')])
                    status=206; extra.append(('Content-Range',f'bytes {start}-{end}/{size}'))
                self.headers4(status,'video/mp4',end-start+1,extra)
                if self.command == 'HEAD': return
                f.seek(start)
                left=end-start+1
                try:
                    while left:
                        b=f.read(min(left,256*1024))
                        if not b: break
                        self.wfile.write(b); left-=len(b)
                except (BrokenPipeError,ConnectionResetError): pass
    server=ThreadingHTTPServer(('127.0.0.1',8765),Handler)
    threading.Thread(target=server.serve_forever,daemon=True).start()
    print('Samuka Private | servidor local OK | chave em',tokenfile,flush=True)
    ENGINE_STATUS['privatePreview']=True
    def tailscale_start():
        exe=shutil.which('tailscale') or str(Path(os.environ.get('ProgramFiles','C:/Program Files'))/'Tailscale'/'tailscale.exe')
        last = None
        while True:
            try:
                info=json.loads(subprocess.check_output([exe,'status','--json'],timeout=15))
                if info.get('BackendState')!='Running': raise RuntimeError('Tailscale desconectado')
                dns=info['Self']['DNSName'].rstrip('.')
                if not dns.endswith('.ts.net'): raise RuntimeError('MagicDNS indisponivel')
                if last != dns:
                    result=subprocess.run([exe,'serve','--bg','http://127.0.0.1:8765'],capture_output=True,text=True,timeout=30)
                    if result.returncode: raise RuntimeError(result.stderr.strip()[:300])
                    ENGINE_STATUS['privateHttps']=True
                    print('Samuka HTTPS | https://'+dns,flush=True)
                last = dns
            except Exception as exc:
                ENGINE_STATUS['privateHttps']=False
                if last is not False:
                    print('Samuka HTTPS indisponivel |',str(exc)[:300],flush=True)
                last = False
            time.sleep(30)
    threading.Thread(target=tailscale_start,daemon=True).start()
    return server



def reset_pairing5():
    with db4() as db:
        schema5(db)
        db.execute('DELETE FROM preview_device')
    (CONFIG/'preview-key.txt').write_text(secrets.token_urlsafe(32),encoding='ascii')
    (CONFIG/'preview-account.txt').unlink(missing_ok=True)


def main():
    CONFIG.mkdir(parents=True, exist_ok=True)
    config = CONFIG / "fila.txt"
    if "--setup" in sys.argv or not config.exists():
        queue = input("Cole o código da fila mostrado pelo Estúdio: ").strip()
        drive(queue, "lsjson", REMOTE, "--max-depth", "1")
        config.write_text(queue, encoding="utf-8")
    queue = config.read_text(encoding="utf-8").strip()
    for name in ["ffmpeg","ffprobe","yt-dlp","rclone","deno"]:
        if not shutil.which(name):
            raise SystemExit("Ferramenta ausente no PATH: "+name)
    import msvcrt
    with (CONFIG / "worker.lock").open("a+b") as lock:
        lock.seek(0)
        try:
            msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError:
            raise SystemExit("O Estúdio já está rodando neste computador.")
        if '--reset-pairing' in sys.argv:
            reset_pairing5()
        try:
            start_performance_manager()
        except Exception as exc:
            print("Performance Manager indisponivel:", exc, flush=True)
        try:
            init_engine()
        except Exception as exc:
            print("Diagnostico V2 indisponivel; mantendo Worker original:", exc, flush=True)
        try:
            private_server = start_private4()
        except Exception as exc:
            print("Preview privado indisponivel:", exc, flush=True)
        completed = set()
        for cmd in (["yt-dlp", "-U"], ["winget", "upgrade", "--id", "yt-dlp.yt-dlp", "--silent"]):
            try:
                run(cmd)
                break
            except Exception:
                pass
        threading.Thread(target=heartbeat, args=(queue,), daemon=True).start()
        print("Samuka Estúdio conectado. Deixe esta janela aberta.", flush=True)
        while True:
            try:
                cycle(queue, completed)
            except Exception as exc:
                print("Falha ao consultar o Drive:", exc, flush=True)
            try:
                studio_cycle()
            except Exception as exc:
                print("Falha na fila YouTube Studio:", exc, flush=True)
            time.sleep(15)


if __name__ == "__main__":
    main()
