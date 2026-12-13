# Measures, on Windows, how WideCharToMultiByte() (default flags: best fit on) converts every BMP character above
# 0x7F to the OEM and ANSI code pages of the Windows locales: one file per code page, cp<N>.txt, with a line
# "E XXXX BYTES" for a character the code page has (it converts back to itself) and "B XXXX BYTES" for a best fit.
# Characters without either (the default character '?') are left out. scripts/gen-fat-codepages.py turns the files
# into Sources/RufusCore/FATCodePageData.swift.
# usage: powershell -ExecutionPolicy Bypass -File measure-codepages.ps1 <output directory>
param([string]$Out = ".")
Add-Type -Namespace W -Name N -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern int WideCharToMultiByte(uint cp, uint flags, char[] w, int wn, byte[] m, int mn, System.IntPtr def, out int usedDef);
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern int MultiByteToWideChar(uint cp, uint flags, byte[] m, int mn, char[] w, int wn);
public static string Fits(uint cp) {
  var sb = new System.Text.StringBuilder();
  var w = new char[1]; var m = new byte[4]; var back = new char[4];
  for (int c = 0x80; c <= 0xFFFF; c++) {
    if (c >= 0xD800 && c <= 0xDFFF) continue;
    w[0] = (char)c; int used;
    int n = WideCharToMultiByte(cp, 0, w, 1, m, 4, System.IntPtr.Zero, out used);
    if (n <= 0 || used != 0) continue;
    int k = MultiByteToWideChar(cp, 0, m, n, back, 4);
    bool exact = k == 1 && back[0] == (char)c;
    sb.Append(exact ? "E " : "B ").Append(c.ToString("X4")).Append(' ');
    for (int i = 0; i < n; i++) sb.Append(m[i].ToString("X2"));
    sb.Append('\n');
  }
  return sb.ToString();
}
'@
$cps = 437, 720, 737, 775, 850, 852, 855, 857, 862, 866, 874, 1258, 932, 936, 949, 950, 1250, 1251, 1252, 1253, 1254, 1255, 1256, 1257
foreach ($cp in $cps) {
  [IO.File]::WriteAllText((Join-Path (Resolve-Path $Out) "cp$cp.txt"), [W.N]::Fits($cp))
  "cp $cp"
}
