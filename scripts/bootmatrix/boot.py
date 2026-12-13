#!/usr/bin/env python3
"""Boot a disk image (snapshot=on) in QEMU headless, watch it through QMP screendumps (+ OCR) and the serial log.

boot.py IMG MODE OUT --wait S [--match REGEX] [--every S] [--on 'REGEX=>key,key;REGEX2=>...'] [--mem MB] [--smp N]
MODE: bios | uefi | sb (UEFI + Secure Boot: the vars file in $SBVARS, see docs/TESTING.md) | arm64 (HVF, edk2)
Writes OUT.png (last screen), OUT.ocr.txt (the text of every screen), OUT.serial.txt; OUT.ctl is a second QMP
socket for qmpctl.py. Stops at the first screen/serial text matching --match (pass), when OUT.stop appears, or after
--wait seconds. QEMU is stopped by its PID. Guest RAM is capped at 3 GB.
"""
import argparse, json, os, re, signal, socket, subprocess, sys, tempfile, time

S = os.path.dirname(os.path.abspath(__file__))
Q = subprocess.run(["brew", "--prefix", "qemu"], capture_output=True, text=True).stdout.strip() + "/share/qemu"
OCR = os.path.join(tempfile.gettempdir(), "macrufus-bootmatrix-ocr")
if not os.path.exists(OCR):
    subprocess.run(["swiftc", "-O", "-o", OCR, f"{S}/ocr.swift"], check=True)
ap = argparse.ArgumentParser()
ap.add_argument("img"); ap.add_argument("mode"); ap.add_argument("out")
ap.add_argument("--wait", type=int, default=300); ap.add_argument("--match"); ap.add_argument("--every", type=int, default=20)
ap.add_argument("--on", default=""); ap.add_argument("--mem", type=int, default=2048); ap.add_argument("--smp", type=int, default=4)
ap.add_argument("--extra", default=""); ap.add_argument("--usb", default="qemu-xhci"); ap.add_argument("--keepshots", action="store_true")
ap.add_argument("--nosnap", action="store_true")
a = ap.parse_args()
assert a.mem <= 3072

out = a.out; sock = out + ".qmp"; vars_ = out + ".vars.fd"
for f in (sock,):
    if os.path.exists(f): os.remove(f)
drive = ["-device", a.usb, "-device", "usb-storage,drive=u,bootindex=0",
         "-drive", f"file={a.img},format=raw,if=none,id=u" + ("" if a.nosnap else ",snapshot=on")]
if a.mode == "arm64":
    subprocess.run(["cp", f"{Q}/edk2-arm-vars.fd", vars_], check=True)
    cmd = ["qemu-system-aarch64", "-M", "virt,highmem=on", "-accel", "hvf", "-cpu", "host", "-m", str(a.mem), "-smp", str(a.smp),
           "-drive", f"if=pflash,format=raw,readonly=on,file={Q}/edk2-aarch64-code.fd", "-drive", f"if=pflash,format=raw,file={vars_}",
           "-device", "ramfb"] + drive + ["-device", "usb-kbd", "-device", "usb-tablet"]
else:
    cmd = ["qemu-system-x86_64", "-cpu", "max", "-m", str(a.mem), "-smp", str(a.smp)]
    if a.mode == "uefi":
        subprocess.run(["cp", f"{Q}/edk2-i386-vars.fd", vars_], check=True)
        cmd += ["-machine", "q35", "-drive", f"if=pflash,format=raw,readonly=on,file={Q}/edk2-x86_64-code.fd",
                "-drive", f"if=pflash,format=raw,file={vars_}"]
    elif a.mode == "sb":
        subprocess.run(["cp", os.environ["SBVARS"], vars_], check=True)
        cmd += ["-machine", "q35,smm=on", "-global", "driver=cfi.pflash01,property=secure,value=on",
                "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={Q}/edk2-x86_64-secure-code.fd",
                "-drive", f"if=pflash,format=raw,unit=1,file={vars_}"]
    cmd += ["-vga", "std"] + drive + ["-device", "usb-tablet"]
cmd += ["-display", "none", "-qmp", f"unix:{sock},server,nowait", "-qmp", f"unix:{out}.ctl,server,nowait", "-serial", f"file:{out}.serial.txt", "-net", "none"]
cmd += a.extra.split()
log = open(out + ".log", "w")
log.write(" ".join(cmd) + "\n"); log.flush()
p = subprocess.Popen(cmd, stdout=log, stderr=log)
open(out + ".pid", "w").write(str(p.pid))

class QMP:
    def __init__(self):
        for _ in range(150):
            if p.poll() is not None: sys.exit("QEMU failed: " + open(out + ".log").read()[-800:])
            try:
                self.s = socket.socket(socket.AF_UNIX); self.s.connect(sock); break
            except OSError: time.sleep(0.2)
        self.f = self.s.makefile("rw"); self.f.readline(); self.cmd("qmp_capabilities")
    def cmd(self, c, **args):
        self.f.write(json.dumps({"execute": c, "arguments": args} if args else {"execute": c}) + "\n"); self.f.flush()
        while True:
            r = json.loads(self.f.readline())
            if "return" in r or "error" in r: return r

def ocr(png):
    r = subprocess.run([OCR, png], capture_output=True, text=True)
    return "\n".join(r.stdout.splitlines()[1:])

def shot(q, name):
    ppm = name + ".ppm"; png = name + ".png"
    q.cmd("screendump", filename=ppm)
    time.sleep(0.5)
    if not os.path.exists(ppm): return ""
    subprocess.run(["sips", "-s", "format", "png", ppm, "--out", png], capture_output=True); os.remove(ppm)
    return ocr(png)

rules = []
for part in filter(None, a.on.split(";")):
    rx, keys = part.split("=>"); rules.append([re.compile(rx, re.I | re.S), keys.split(","), False])
q = QMP(); t0 = time.time(); n = 0; status = "TIMEOUT"; text = ""
ocrlog = open(out + ".ocr.txt", "w")
try:
    while time.time() - t0 < a.wait:
        time.sleep(a.every)
        if p.poll() is not None: status = f"QEMU EXITED {p.returncode}"; break
        if os.path.exists(out + ".stop"): status = "STOPPED"; os.remove(out + ".stop"); break
        n += 1; el = int(time.time() - t0)
        name = f"{out}.t{el:05d}"
        text = shot(q, name)
        try: serial = open(out + ".serial.txt", errors="replace").read()[-4000:]
        except OSError: serial = ""
        ocrlog.write(f"--- t={el}s\n{text}\n"); ocrlog.flush()
        if not a.keepshots and n > 1 and os.path.exists(prev + ".png"): os.remove(prev + ".png")
        prev = name
        for r in rules:
            if not r[2] and (r[0].search(text) or r[0].search(serial)):
                r[2] = True; ocrlog.write(f"[keys {r[1]} at t={el}s]\n")
                for k in r[1]:
                    if k.startswith("sleep"): time.sleep(int(k[5:])); continue
                    q.cmd("send-key", keys=[{"type": "qcode", "data": x} for x in k.split("-")]); time.sleep(0.6)
        if a.match and (re.search(a.match, text, re.I | re.S) or re.search(a.match, serial, re.I | re.S)):
            status = f"MATCH at {el}s"; break
    if p.poll() is None:
        shot(q, out)
finally:
    try: q.cmd("quit")
    except Exception: pass
    for _ in range(20):
        if p.poll() is not None: break
        time.sleep(0.5)
    if p.poll() is None: os.kill(p.pid, signal.SIGKILL)
    for f in (sock, vars_, out + ".ctl"):
        if os.path.exists(f): os.remove(f)
    if not a.keepshots and n > 0 and os.path.exists(prev + ".png") and os.path.exists(out + ".png"): os.remove(prev + ".png")
print(status, f"elapsed {int(time.time()-t0)}s")
print("last screen text:", " | ".join(text.splitlines()[:25]))
