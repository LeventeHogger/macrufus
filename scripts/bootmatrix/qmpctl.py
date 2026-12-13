#!/usr/bin/env python3
"""Drive a VM that boot.py runs: qmpctl.py OUT cmd ...   (OUT.ctl is boot.py's second QMP socket)
  shot NAME        screendump of the VM to NAME.png (never the Mac's screen), prints its OCR text
  keys k1 k2 ...   send keys (QEMU qcode names, combos with '-', e.g. alt-n, shift-tab); 'sleepN' pauses N s
  type TEXT        type ASCII text on a US layout
  typehu TEXT      type on a Hungarian layout (Windows Setup of a hu-hu ISO)
  reset-esc        reset the VM and press Esc for 10 s (edk2 setup, e.g. its Boot Manager and UEFI shell)
  hmp CMD          a human monitor command, e.g. 'info registers'
"""
import json, os, socket, subprocess, sys, tempfile, time
OCR = os.path.join(tempfile.gettempdir(), "macrufus-bootmatrix-ocr")   # built by boot.py
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1] + ".ctl"); f = s.makefile("rw"); f.readline()
def cmd(c, **a):
    f.write(json.dumps({"execute": c, "arguments": a} if a else {"execute": c}) + "\n"); f.flush()
    while True:
        r = json.loads(f.readline())
        if "return" in r or "error" in r: return r
cmd("qmp_capabilities")
def key(k):
    cmd("send-key", keys=[{"type": "qcode", "data": x} for x in k.split("-")]); time.sleep(0.5)
def typeout(text, m):
    for ch in text:
        if ch in m: key(m[ch])
        elif ch.isupper(): key("shift-" + ch.lower())
        else: key(ch)
op = sys.argv[2]
if op == "shot":
    name = os.path.abspath(sys.argv[3]); cmd("screendump", filename=name + ".ppm"); time.sleep(0.5)
    subprocess.run(["sips", "-s", "format", "png", name + ".ppm", "--out", name + ".png"], capture_output=True)
    os.remove(name + ".ppm")
    print(subprocess.run([OCR, name + ".png"], capture_output=True, text=True).stdout)
elif op == "keys":
    for k in sys.argv[3:]:
        if k.startswith("sleep"): time.sleep(int(k[5:]))
        else: key(k)
elif op == "type":
    typeout(" ".join(sys.argv[3:]), {
        " ": "spc", "-": "minus", ".": "dot", "/": "slash", "\\": "backslash", ">": "shift-dot", "|": "shift-backslash",
        ":": "shift-semicolon", "_": "shift-minus", "=": "equal", ";": "semicolon", ",": "comma", "'": "apostrophe",
        '"': "shift-apostrophe", "*": "shift-8", "~": "shift-grave_accent", "$": "shift-4", "(": "shift-9", ")": "shift-0",
        "&": "shift-7"})
elif op == "typehu":
    typeout(" ".join(sys.argv[3:]), {
        " ": "spc", "\\": "alt_r-q", "$": "alt_r-semicolon", ":": "shift-dot", ".": "dot", "-": "slash", "*": "alt_r-slash",
        '"': "shift-2", "0": "grave_accent", "y": "z", "z": "y", "Y": "shift-z", "Z": "shift-y", "|": "alt_r-w",
        "/": "shift-6"})
elif op == "reset-esc":
    cmd("system_reset")
    for i in range(40):
        cmd("send-key", keys=[{"type": "qcode", "data": "esc"}]); time.sleep(0.25)
elif op == "hmp":
    print(cmd("human-monitor-command", **{"command-line": " ".join(sys.argv[3:])}).get("return", ""))
