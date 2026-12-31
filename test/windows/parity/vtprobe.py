#!/usr/bin/env python3
"""Runs inside a terminal. Sends VT queries, records replies as JSON.
usage: vtprobe.py OUT.json"""
import json, os, sys, time
WIN = os.name == "nt"
QUIET = 0.12 if WIN else 0.04
if WIN:
    import ctypes, msvcrt
    from ctypes import wintypes
    k = ctypes.windll.kernel32
    k.GetStdHandle.restype = wintypes.HANDLE
    hin, hout = wintypes.HANDLE(k.GetStdHandle(-10)), wintypes.HANDLE(k.GetStdHandle(-11))
    im, om = wintypes.DWORD(), wintypes.DWORD()
    k.GetConsoleMode(hin, ctypes.byref(im)); k.GetConsoleMode(hout, ctypes.byref(om))
    k.SetConsoleMode(hin, 0x0200); k.SetConsoleMode(hout, om.value | 0x5)
    k.SetConsoleOutputCP(65001); k.SetConsoleCP(65001)
    def avail():
        n = wintypes.DWORD(); k.GetNumberOfConsoleInputEvents(hin, ctypes.byref(n)); return n.value
    def rd(t):
        out = b""; end = time.time() + t
        while time.time() < end:
            if msvcrt.kbhit():
                out += msvcrt.getwch().encode("utf-8", "surrogatepass"); end = min(end, time.time() + QUIET)
            else: time.sleep(0.005)
        return out
    def restore():
        k.SetConsoleMode(hin, im.value); k.SetConsoleMode(hout, om.value)
else:
    import termios, tty, select
    fd = sys.stdin.fileno(); old = termios.tcgetattr(fd); tty.setraw(fd)
    def rd(t):
        out = b""; end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([fd], [], [], max(0, end - time.time()))
            if r: out += os.read(fd, 65536); end = min(end, time.time() + QUIET)
        return out
    def restore(): termios.tcsetattr(fd, termios.TCSANOW, old)
def w(s):
    b = s.encode() if isinstance(s, str) else s
    sys.stdout.buffer.write(b); sys.stdout.buffer.flush()
E = "\x1b"
def hexs(s): return s.encode().hex().upper()
Q = {"da1": E+"[c", "da2": E+"[>c", "da3": E+"[=c", "xtversion": E+"[>q", "dsr_ok": E+"[5n",
     "dsr_colorscheme": E+"[?996n", "kitty_kb": E+"[?u", "xtwinops_14": E+"[14t", "xtwinops_16": E+"[16t",
     "xtwinops_18": E+"[18t", "xtwinops_21": E+"[21t", "enq": "\x05", "modify_other": E+"[?4m",
     "decrqss_sgr": E+"P$qm"+E+"\\", "decrqss_cursor": E+"P$q q"+E+"\\", "decrqss_stbm": E+"P$qr"+E+"\\",
     "decrqss_slrm": E+"P$qs"+E+"\\", "osc4_1": E+"]4;1;?"+E+"\\", "osc10": E+"]10;?"+E+"\\",
     "osc11": E+"]11;?"+E+"\\", "osc12": E+"]12;?"+E+"\\", "osc21": E+"]21;foreground=?;background=?;cursor=?"+E+"\\",
     "kitty_gfx": E+"_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA"+E+"\\"}
for n in "TN Co RGB Su Tc Ms Ss Se setrgbf smcup XF fullkbd Sync".split(): Q["xtgettcap_"+n] = E+"P+q"+hexs(n)+E+"\\"
for m in [1,3,4,5,6,7,12,25,40,45,47,66,69,1000,1002,1003,1004,1005,1006,1007,1015,1016,1035,1036,1039,1045,1047,1048,1049,2004,2026,2027,2031,2048,5522,9001]:
    Q["decrqm_%d" % m] = E+"[?%d$p" % m
for m in [2,4,12,20]: Q["decrqm_ansi_%d" % m] = E+"[%d$p" % m
def cur():
    w(E+"[6n"); return rd(0.25).decode("latin1")
CUR = {"wide": "\u4e2d\u6587", "emoji": "\U0001F600", "zwj_family": "\U0001F468\u200D\U0001F469\u200D\U0001F467",
  "flag": "\U0001F1FA\U0001F1F8", "vs16_heart": "\u2764\uFE0F", "vs15": "\u231A\uFE0E", "skin": "\U0001F44D\U0001F3FD",
  "combining": "e\u0301", "keycap": "1\uFE0F\u20E3", "devanagari": "\u0915\u094D\u0937", "tab": "ab\tc",
  "wrap_edge": E+"[1;9999HX", "wrap_past": E+"[1;9999HXY", "cha": E+"[10G", "cup_clamp": E+"[9999;9999H",
  "origin": E+"[5;10r"+E+"[?6h"+E+"[1;1H", "decslrm": E+"[?69h"+E+"[5;20s"+E+"[1;1H", "rep": "a"+E+"[5b",
  "cht": E+"[3I", "cbt": E+"[1;30H"+E+"[2Z", "bs_wrap": "\r\n\x08", "ri_top": E+"[1;1H"+E+"M", "nel": "abc"+E+"E",
  "ind": "abc"+E+"D", "vpa": E+"[7d", "hpr": E+"[4a", "decsc": E+"[3;3H"+E+"7"+E+"[9;9H"+E+"8", "zwsp": "a\u200bb",
  "decaln": E+"#8"}
res = {"replies": {}, "cursor": {}, "env": {x: os.environ.get(x) for x in ["TERM","COLORTERM","TERM_PROGRAM","TERM_PROGRAM_VERSION","GHOSTTY_SHELL_FEATURES"]}}
try:
    rd(0.5)
    sz = os.get_terminal_size(); res["size"] = [sz.columns, sz.lines]
    for n, q in Q.items():
        w(q); res["replies"][n] = rd(0.35).decode("latin1")
    for n, s in CUR.items():
        w(E+"[r"+E+"[?6l"+E+"[?69l"+E+"[2J"+E+"[2;1H"); w(s); res["cursor"][n] = cur()
    w(E+"[r"+E+"[?6l"+E+"[?69l"+E+"[2J"+E+"[1;1H")
    for ev, on in [("sgr_then_decrqss", E+"[1;3;4:3;38;2;1;2;3;48;5;17m"), ("cursor_style", E+"[5 q")]:
        w(on); w(E+"P$q"+("m" if "sgr" in ev else " q")+E+"\\"); res["replies"][ev] = rd(0.35).decode("latin1"); w(E+"[0m"+E+"[0 q")
    w(E+"[?1049h"); w(E+"[?1049$p"); res["replies"]["alt_on"] = rd(0.35).decode("latin1"); w(E+"[?1049l")
    w(E+"[>1u"+E+"[?u"); res["replies"]["kitty_push"] = rd(0.35).decode("latin1"); w(E+"[<u")
    w(E+"[8;24;90t"); time.sleep(1); sz = os.get_terminal_size(); res["csi8t_24x90"] = [sz.columns, sz.lines]; rd(0.1)
finally:
    restore()
    with open(sys.argv[1], "w") as f: json.dump(res, f, indent=1, sort_keys=True)
