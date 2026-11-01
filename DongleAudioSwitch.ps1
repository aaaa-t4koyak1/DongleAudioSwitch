# DongleAudioSwitch.ps1
#
# USBドングル接続のワイヤレスイヤホンを「つないだ／外した」ときに、
# Windows の既定の再生デバイス（出力先）を自動で切り替える常駐ツール。
#
# ドングルは挿しっぱなしなので、イヤホンをケースにしまっても Windows 上の出力先は消えず、
# Windows は自分では切り替えない。そこでドングルが送ってくる接続状態の通知を読み取って切り替える。
#
# 起動は同じフォルダの Start.bat から。管理者権限は不要。
# 設定・状態:   %APPDATA%\DongleAudioSwitch\
# ログ:         %LOCALAPPDATA%\DongleAudioSwitch\log.txt
#
# MIT License (c) 2026 @_t4koyak1
# ソニーとは関係のない非公式ツールです。

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

$source = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace DongleAudioSwitch
{
    // ==================================================================
    // 既定の再生デバイスの取得・変更
    // ==================================================================

    // 既定のデバイスを変更する非公開COM。Windows の「サウンド」設定と同じ操作になる
    [Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IPolicyConfig
    {
        // SetDefaultEndpoint より前のメソッドは呼ばないが、vtable の順序を保つために宣言が必要
        [PreserveSig] int GetMixFormat(string id, out IntPtr fmt);
        [PreserveSig] int GetDeviceFormat(string id, bool def, out IntPtr fmt);
        [PreserveSig] int ResetDeviceFormat(string id);
        [PreserveSig] int SetDeviceFormat(string id, IntPtr end, IntPtr mix);
        [PreserveSig] int GetProcessingPeriod(string id, bool def, out long def2, out long min);
        [PreserveSig] int SetProcessingPeriod(string id, ref long period);
        [PreserveSig] int GetShareMode(string id, out IntPtr mode);
        [PreserveSig] int SetShareMode(string id, IntPtr mode);
        [PreserveSig] int GetPropertyValue(string id, bool store, ref IntPtr key, out IntPtr val);
        [PreserveSig] int SetPropertyValue(string id, bool store, ref IntPtr key, ref IntPtr val);
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string deviceId, int role);
        [PreserveSig] int SetEndpointVisibility(string id, bool visible);
    }
    [ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")]
    internal class CPolicyConfigClient { }

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
    }
    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int ctx, IntPtr p, out IntPtr o);
        [PreserveSig] int OpenPropertyStore(int access, out IntPtr store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    }
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    internal class MMDeviceEnumerator { }

    public class Endpoint
    {
        public string Id;      // {0.0.0.00000000}.{guid}
        public string Name;    // 例: スピーカー (INZONE Buds - Game)
        public string Device;  // 例: INZONE Buds - Game
    }

    public static class Audio
    {
        // role: 0=eConsole, 1=eMultimedia, 2=eCommunications
        const string RenderKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render";
        const string NameProp = "{a45c254e-df1c-4efd-8020-67d146a850e0},2";
        const string DeviceProp = "{b3f8fa53-0004-438e-9003-51a46e139bfc},6";
        const string IdPrefix = "{0.0.0.00000000}.";

        // 有効（ACTIVE）な再生デバイスの一覧
        public static List<Endpoint> ListActive()
        {
            List<Endpoint> list = new List<Endpoint>();
            using (RegistryKey root = Registry.LocalMachine.OpenSubKey(RenderKey))
            {
                if (root == null) return list;
                foreach (string guid in root.GetSubKeyNames())
                {
                    Endpoint e = Read(root, guid, true);
                    if (e != null) list.Add(e);
                }
            }
            list.Sort(delegate(Endpoint a, Endpoint b) { return string.Compare(a.Name, b.Name, StringComparison.CurrentCulture); });
            return list;
        }

        // デバイス名に match を含む、有効な再生デバイス
        public static Endpoint FindActiveByDevice(string match)
        {
            foreach (Endpoint e in ListActive())
                if (e.Device != null && e.Device.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0) return e;
            return null;
        }

        public static bool IsActive(string id)
        {
            if (string.IsNullOrEmpty(id)) return false;
            foreach (Endpoint e in ListActive()) if (Same(e.Id, id)) return true;
            return false;
        }

        // 無効になっているデバイスも含めて表示名を返す。見つからなければ ID をそのまま返す
        public static string NameOf(string id)
        {
            if (string.IsNullOrEmpty(id)) return "";
            string guid = id.StartsWith(IdPrefix, StringComparison.OrdinalIgnoreCase) ? id.Substring(IdPrefix.Length) : id;
            using (RegistryKey root = Registry.LocalMachine.OpenSubKey(RenderKey))
            {
                if (root != null)
                {
                    Endpoint e = Read(root, guid, false);
                    if (e != null) return e.Name;
                }
            }
            return id;
        }

        static Endpoint Read(RegistryKey root, string guid, bool activeOnly)
        {
            using (RegistryKey ep = root.OpenSubKey(guid))
            {
                if (ep == null) return null;
                object state = ep.GetValue("DeviceState");
                if (state == null) return null;
                if (activeOnly && (((int)state) & 0xFF) != 1) return null;
                string name = null, device = null;
                using (RegistryKey props = ep.OpenSubKey("Properties"))
                {
                    if (props != null)
                    {
                        name = props.GetValue(NameProp) as string;
                        device = props.GetValue(DeviceProp) as string;
                    }
                }
                Endpoint e = new Endpoint();
                e.Id = IdPrefix + guid;
                e.Device = device;
                e.Name = (name ?? "?") + (device != null ? " (" + device + ")" : "");
                return e;
            }
        }

        public static string GetDefault(int role)
        {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)(new MMDeviceEnumerator());
            try
            {
                IMMDevice dev;
                if (en.GetDefaultAudioEndpoint(0, role, out dev) != 0 || dev == null) return null;
                string id;
                dev.GetId(out id);
                Marshal.ReleaseComObject(dev);
                return id;
            }
            finally { Marshal.ReleaseComObject(en); }
        }

        public static void SetDefault(string id, params int[] roles)
        {
            IPolicyConfig pc = (IPolicyConfig)(new CPolicyConfigClient());
            try
            {
                foreach (int role in roles)
                {
                    int hr = pc.SetDefaultEndpoint(id, role);
                    if (hr != 0) throw new Exception("SetDefaultEndpoint role=" + role + " hr=0x" + hr.ToString("X8"));
                }
            }
            finally { Marshal.ReleaseComObject(pc); }
        }

        public static bool Same(string a, string b)
        {
            return !string.IsNullOrEmpty(a) && !string.IsNullOrEmpty(b) && string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
        }
    }

    // ==================================================================
    // HID（ドングルの制御用インターフェース）
    // ==================================================================

    public static class Hid
    {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
        [DllImport("hid.dll")] static extern bool HidD_GetPreparsedData(SafeFileHandle h, out IntPtr p);
        [DllImport("hid.dll")] static extern bool HidD_FreePreparsedData(IntPtr p);
        [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr p, out HidCaps caps);
        [StructLayout(LayoutKind.Sequential)]
        struct HidCaps
        {
            public ushort Usage, UsagePage, InputReportByteLength, OutputReportByteLength, FeatureReportByteLength;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 17)] public ushort[] Reserved;
            public ushort a, b, c, d, e, f, g, h, i, j;
        }

        const string HidClassGuid = "{4d1e55b2-f16f-11cf-88cb-001111000030}";

        // vidPid（例 "VID_054C&PID_0EC2"）の HID コレクションのうち、UsagePage と入力レポート長が合うものを
        // 読み取り専用・共有で開く。パスの COL 番号ではなく能力で探す。見つからなければ null
        public static SafeFileHandle Open(string vidPid, ushort usagePage, int minInputLength, out int inputLength)
        {
            inputLength = 0;
            using (RegistryKey hid = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Enum\HID"))
            {
                if (hid == null) return null;
                foreach (string dev in hid.GetSubKeyNames())
                {
                    if (!dev.StartsWith(vidPid, StringComparison.OrdinalIgnoreCase)) continue;
                    using (RegistryKey dk = hid.OpenSubKey(dev))
                    {
                        if (dk == null) continue;
                        foreach (string inst in dk.GetSubKeyNames())
                        {
                            // 今は挿さっていないインスタンスも列挙されるが、それは開けないので飛ばされる
                            string path = @"\\?\HID#" + dev + "#" + inst + "#" + HidClassGuid;
                            SafeFileHandle h = CreateFile(path, 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
                            if (h.IsInvalid) { h.Dispose(); continue; }
                            HidCaps caps = new HidCaps();
                            IntPtr p;
                            if (HidD_GetPreparsedData(h, out p))
                            {
                                HidP_GetCaps(p, out caps);
                                HidD_FreePreparsedData(p);
                            }
                            if (caps.UsagePage == usagePage && caps.InputReportByteLength >= minInputLength)
                            {
                                inputLength = caps.InputReportByteLength;
                                return h;
                            }
                            h.Dispose();
                        }
                    }
                }
            }
            return null;
        }
    }

    // ==================================================================
    // 機種ごとの接続検知
    // ==================================================================

    public interface IDetectorHost
    {
        void State(bool connected);   // イヤホンの接続状態が分かったとき
        void Status(string text);     // 画面に出す状況の説明が変わったとき
        void Reset();                 // ドングルを開き直したとき（次の通知を必ず反映させる）
    }

    // 対応機種を増やすときは、このクラスを継承して All に追加する
    public abstract class DeviceProfile
    {
        public abstract string Id { get; }
        public abstract string DisplayName { get; }
        // 「自動」を選んだときに切り替える出力先（デバイス名の一部）
        public abstract string DefaultTargetDevice { get; }
        // ドングルを監視し続ける。戻らない
        public abstract void Run(IDetectorHost host);

        public static readonly DeviceProfile[] All = new DeviceProfile[] { new InzoneBudsProfile() };

        public static DeviceProfile Find(string id)
        {
            foreach (DeviceProfile p in All) if (p.Id == id) return p;
            return All[0];
        }
    }

    // Sony INZONE Buds（WF-G700N）の USB トランシーバー（VID_054C&PID_0EC2）
    //
    // 制御用の HID コレクション（UsagePage 0xFF04、64バイト）に、イヤホンの接続/切断の通知が届く。
    // 実測した形式:
    //   [0]=0x02 [8]=0x12 [9]=0x01 [10]=0xA0（機器からの自発的な通知）
    //   [13]=片側の接続 [14]=もう片側の接続（0/1）
    //   接続時は 0,1 → 1,1、切断時は 1,0 → 0,0 の順で届く
    // [10]=0x10 は INZONE Hub の問い合わせへの応答で、レイアウトが違うので使わない。
    // INZONE Hub と同時に開いても、どちらにも同じ通知が届く。
    public class InzoneBudsProfile : DeviceProfile
    {
        public override string Id { get { return "inzone-buds"; } }
        public override string DisplayName { get { return "INZONE Buds（USBトランシーバー）"; } }
        public override string DefaultTargetDevice { get { return "INZONE Buds - Game"; } }

        public override void Run(IDetectorHost host)
        {
            bool waitingLogged = false;
            while (true)
            {
                int inLen;
                SafeFileHandle h = Hid.Open("VID_054C&PID_0EC2", 0xFF04, 16, out inLen);
                if (h == null)
                {
                    host.Status("ドングルが見つかりません");
                    if (!waitingLogged) { Log.Write("ドングルが見つからないので待機"); waitingLogged = true; }
                    Thread.Sleep(5000);
                    continue;
                }
                waitingLogged = false;
                host.Reset();
                host.Status("待機中（次の接続/切断から反映）");
                Log.Write("ドングルの監視を開始");
                try
                {
                    using (FileStream fs = new FileStream(h, FileAccess.Read, inLen, false))
                    {
                        byte[] buf = new byte[inLen];
                        while (true)
                        {
                            int n = fs.Read(buf, 0, buf.Length);
                            if (n <= 0) break;
                            if (n < 16 || buf[0] != 0x02 || buf[8] != 0x12 || buf[9] != 0x01 || buf[10] != 0xA0) continue;
                            Log.Write("通知 " + buf[13] + "," + buf[14]);
                            host.State(buf[13] != 0 || buf[14] != 0);
                        }
                    }
                }
                catch (Exception e)
                {
                    // スリープ復帰やドングルの抜き挿しでここに来る。少し待って開き直す
                    Log.Write("ドングルの読み取りが終了: " + e.Message);
                }
                h.Dispose();
                host.Reset();
                Thread.Sleep(3000);
            }
        }
    }

    // ==================================================================
    // 設定・状態・ログ
    // ==================================================================

    static class Ini
    {
        public static Dictionary<string, string> Read(string path)
        {
            Dictionary<string, string> d = new Dictionary<string, string>();
            if (!File.Exists(path)) return d;
            foreach (string line in File.ReadAllLines(path, Encoding.UTF8))
            {
                int i = line.IndexOf('=');
                if (i > 0) d[line.Substring(0, i).Trim()] = line.Substring(i + 1).Trim();
            }
            return d;
        }

        public static void Write(string path, Dictionary<string, string> d)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            List<string> lines = new List<string>();
            foreach (KeyValuePair<string, string> kv in d) lines.Add(kv.Key + "=" + kv.Value);
            File.WriteAllLines(path, lines.ToArray(), new UTF8Encoding(false));
        }

        public static string Get(Dictionary<string, string> d, string key, string def)
        {
            string v;
            return d.TryGetValue(key, out v) ? v : def;
        }
    }

    // 設定画面で選ぶ内容。%APPDATA%\DongleAudioSwitch\settings.ini
    public class Settings
    {
        public string Profile = "inzone-buds";
        public string TargetId = "";     // 空 = 機種の既定（自動）
        public string FallbackId = "";   // 空 = つなぐ直前の出力先
        public bool SwitchComms = false;
        public bool Notify = false;

        public static string Dir
        {
            get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "DongleAudioSwitch"); }
        }
        static string FilePath { get { return Path.Combine(Dir, "settings.ini"); } }

        public static bool Exists() { return File.Exists(FilePath); }

        public static Settings Load()
        {
            Dictionary<string, string> d = Ini.Read(FilePath);
            Settings s = new Settings();
            s.Profile = Ini.Get(d, "Profile", s.Profile);
            s.TargetId = Ini.Get(d, "TargetId", s.TargetId);
            s.FallbackId = Ini.Get(d, "FallbackId", s.FallbackId);
            s.SwitchComms = Ini.Get(d, "SwitchComms", "0") == "1";
            s.Notify = Ini.Get(d, "Notify", "0") == "1";
            return s;
        }

        public void Save()
        {
            Dictionary<string, string> d = new Dictionary<string, string>();
            d["Profile"] = Profile;
            d["TargetId"] = TargetId;
            d["FallbackId"] = FallbackId;
            d["SwitchComms"] = SwitchComms ? "1" : "0";
            d["Notify"] = Notify ? "1" : "0";
            Ini.Write(FilePath, d);
        }

        public Settings Clone() { return (Settings)MemberwiseClone(); }
    }

    // つなぐ直前の出力先。アプリを再起動しても戻せるように保存する。%APPDATA%\DongleAudioSwitch\state.ini
    class SavedState
    {
        public string PrevConsoleId = "";
        public string PrevCommsId = "";

        static string FilePath { get { return Path.Combine(Settings.Dir, "state.ini"); } }

        public static SavedState Load()
        {
            Dictionary<string, string> d = Ini.Read(FilePath);
            SavedState s = new SavedState();
            s.PrevConsoleId = Ini.Get(d, "PrevConsoleId", "");
            s.PrevCommsId = Ini.Get(d, "PrevCommsId", "");
            return s;
        }

        public void Save()
        {
            Dictionary<string, string> d = new Dictionary<string, string>();
            d["PrevConsoleId"] = PrevConsoleId;
            d["PrevCommsId"] = PrevCommsId;
            Ini.Write(FilePath, d);
        }
    }

    public static class Log
    {
        static readonly object lk = new object();

        public static string PathName
        {
            get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"DongleAudioSwitch\log.txt"); }
        }

        public static void Write(string msg)
        {
            try
            {
                lock (lk)
                {
                    string path = PathName;
                    Directory.CreateDirectory(Path.GetDirectoryName(path));
                    // 1MB を超えたら1世代だけ残す
                    FileInfo fi = new FileInfo(path);
                    if (fi.Exists && fi.Length > 1024 * 1024)
                    {
                        if (File.Exists(path + ".old")) File.Delete(path + ".old");
                        File.Move(path, path + ".old");
                    }
                    File.AppendAllText(path, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + "  " + msg + Environment.NewLine, Encoding.UTF8);
                }
            }
            catch { }
        }
    }

    // サインイン時の自動起動（HKCU の Run キー。管理者権限は不要）
    public static class AutoStart
    {
        const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
        const string ValueName = "DongleAudioSwitch";

        public static bool IsEnabled()
        {
            using (RegistryKey k = Registry.CurrentUser.OpenSubKey(RunKey))
            {
                return k != null && k.GetValue(ValueName) != null;
            }
        }

        public static void Set(bool enable, string scriptPath)
        {
            using (RegistryKey k = Registry.CurrentUser.CreateSubKey(RunKey))
            {
                if (enable) k.SetValue(ValueName, Command(scriptPath));
                else if (k.GetValue(ValueName) != null) k.DeleteValue(ValueName);
            }
        }

        // conhost --headless 経由にすると、起動時に黒い画面が一瞬も出ない
        static string Command(string scriptPath)
        {
            string sys = Environment.SystemDirectory;
            return "\"" + Path.Combine(sys, "conhost.exe") + "\" --headless \"" +
                   Path.Combine(sys, @"WindowsPowerShell\v1.0\powershell.exe") +
                   "\" -NoProfile -ExecutionPolicy Bypass -File \"" + scriptPath + "\"";
        }
    }

    // ==================================================================
    // 切り替えの本体
    // ==================================================================

    public class Engine : IDetectorHost
    {
        readonly object lk = new object();
        readonly DeviceProfile profile;
        readonly SavedState saved;
        Settings settings;
        bool? connected;          // null = まだ分からない
        bool paused;
        string status = "起動中";

        public event Action Changed;           // 状態が変わった（検知スレッドから呼ばれる）
        public event Action<string> Switched;  // 切り替えた（通知用の文言）

        public Engine(Settings s)
        {
            settings = s;
            profile = DeviceProfile.Find(s.Profile);
            saved = SavedState.Load();
        }

        public DeviceProfile Profile { get { return profile; } }
        public bool? Connected { get { lock (lk) { return connected; } } }
        public string StatusText { get { lock (lk) { return status; } } }

        public bool Paused
        {
            get { lock (lk) { return paused; } }
            set
            {
                lock (lk) { paused = value; }
                Log.Write(value ? "一時停止" : "再開");
                Raise();
            }
        }

        public Settings GetSettings() { lock (lk) { return settings.Clone(); } }

        public void UpdateSettings(Settings s)
        {
            lock (lk) { settings = s.Clone(); }
            s.Save();
            Log.Write("設定を保存: 出力先=" + (s.TargetId == "" ? "自動" : Audio.NameOf(s.TargetId)) +
                      " 戻し先=" + (s.FallbackId == "" ? "直前の出力先" : Audio.NameOf(s.FallbackId)) +
                      " 通話用も=" + s.SwitchComms);
        }

        public void Start()
        {
            Log.Write("開始 機種=" + profile.DisplayName);
            Thread t = new Thread(delegate()
            {
                try { profile.Run(this); }
                catch (Exception e)
                {
                    Log.Write("監視が止まった: " + e);
                    ((IDetectorHost)this).Status("エラーで監視が止まりました（ログを確認してください）");
                }
            });
            t.IsBackground = true;
            t.Start();
        }

        void IDetectorHost.Status(string text)
        {
            lock (lk) { status = text; }
            Raise();
        }

        void IDetectorHost.Reset()
        {
            lock (lk) { connected = null; }
        }

        void IDetectorHost.State(bool now)
        {
            string message = null;
            lock (lk)
            {
                if (connected == now) return;
                connected = now;
                status = now ? "イヤホン接続中" : "イヤホン未接続";
                if (paused) Log.Write("一時停止中なので切り替えない");
                else
                {
                    try { message = Apply(now); }
                    catch (Exception e) { Log.Write("切り替えに失敗: " + e.Message); }
                }
            }
            Raise();
            Action<string> h = Switched;
            if (message != null && h != null) h(message);
        }

        // 切り替えたときは通知用の文言を返す。何もしなかったときは null
        string Apply(bool now)
        {
            string target = ResolveTarget();
            if (target == null) { Log.Write("出力先が見つからない（設定を確認してください）"); return null; }
            string targetName = Audio.NameOf(target);

            if (now)
            {
                bool changed = false;
                string cur = Audio.GetDefault(0);
                if (!Audio.Same(cur, target))
                {
                    if (cur != null) saved.PrevConsoleId = cur;
                    Audio.SetDefault(target, 0, 1);
                    changed = true;
                }
                if (settings.SwitchComms)
                {
                    string curC = Audio.GetDefault(2);
                    if (!Audio.Same(curC, target))
                    {
                        if (curC != null) saved.PrevCommsId = curC;
                        Audio.SetDefault(target, 2);
                        changed = true;
                    }
                }
                saved.Save();
                Log.Write(changed ? "接続: " + targetName + " に切り替えた" : "接続: すでに " + targetName);
                return changed ? targetName + " に切り替えました" : null;
            }

            string backTo = null;
            string current = Audio.GetDefault(0);
            if (Audio.Same(current, target))
            {
                backTo = Back(saved.PrevConsoleId);
                if (backTo == null) Log.Write("切断: 戻し先が見つからない（設定で戻し先を選んでください）");
                else Audio.SetDefault(backTo, 0, 1);
            }
            else
            {
                // 外す前に自分で別の出力先を選んでいたら、それを尊重する
                Log.Write("切断: 出力先が " + targetName + " ではないので変更しない");
            }
            if (settings.SwitchComms && Audio.Same(Audio.GetDefault(2), target))
            {
                string backC = Back(saved.PrevCommsId);
                if (backC != null) Audio.SetDefault(backC, 2);
            }
            if (backTo == null) return null;
            string backName = Audio.NameOf(backTo);
            Log.Write("切断: " + backName + " に戻した");
            return backName + " に戻しました";
        }

        string ResolveTarget()
        {
            if (settings.TargetId != "")
            {
                if (Audio.IsActive(settings.TargetId)) return settings.TargetId;
                Log.Write("設定の出力先が使えないので自動で選ぶ: " + Audio.NameOf(settings.TargetId));
            }
            Endpoint e = Audio.FindActiveByDevice(profile.DefaultTargetDevice);
            return e == null ? null : e.Id;
        }

        string Back(string previous)
        {
            if (settings.FallbackId != "")
            {
                if (Audio.IsActive(settings.FallbackId)) return settings.FallbackId;
                Log.Write("設定の戻し先が使えないので直前の出力先に戻す: " + Audio.NameOf(settings.FallbackId));
            }
            return Audio.IsActive(previous) ? previous : null;
        }

        void Raise()
        {
            Action h = Changed;
            if (h != null) h();
        }
    }

    // ==================================================================
    // 設定画面
    // ==================================================================

    class Item
    {
        public string Text, Value;
        public Item(string text, string value) { Text = text; Value = value; }
        public override string ToString() { return Text; }
    }

    public class SettingsForm : Form
    {
        readonly Engine engine;
        readonly string scriptPath;
        readonly ComboBox cbProfile, cbTarget, cbFallback;
        readonly CheckBox chkComms, chkNotify, chkAuto;
        readonly Label lblStatus;

        public SettingsForm(Engine engine, string scriptPath, bool firstRun, Icon icon)
        {
            this.engine = engine;
            this.scriptPath = scriptPath;
            Settings s = engine.GetSettings();

            Text = "DongleAudioSwitch の設定";
            Icon = icon;
            Font = SystemFonts.MessageBoxFont;
            AutoScaleMode = AutoScaleMode.None;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;

            int unit = Font.Height;
            TableLayoutPanel t = new TableLayoutPanel();
            t.ColumnCount = 2;
            t.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            t.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            t.AutoSize = true;
            t.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            t.Padding = new Padding(unit);

            List<Endpoint> eps = Audio.ListActive();

            cbProfile = Combo(unit);
            foreach (DeviceProfile p in DeviceProfile.All)
            {
                cbProfile.Items.Add(new Item(p.DisplayName, p.Id));
                if (p.Id == s.Profile) cbProfile.SelectedIndex = cbProfile.Items.Count - 1;
            }
            if (cbProfile.SelectedIndex < 0) cbProfile.SelectedIndex = 0;
            AddRow(t, "対応機種", cbProfile);

            cbTarget = Combo(unit);
            cbTarget.Items.Add(new Item("自動（" + engine.Profile.DefaultTargetDevice + "）", ""));
            AddEndpoints(cbTarget, eps, s.TargetId);
            AddRow(t, "つないだときの出力先", cbTarget);

            cbFallback = Combo(unit);
            cbFallback.Items.Add(new Item("つなぐ直前の出力先（おすすめ）", ""));
            AddEndpoints(cbFallback, eps, s.FallbackId);
            AddRow(t, "外したときの戻し先", cbFallback);

            chkComms = Check("通話用の出力（既定の通信デバイス）も切り替える", s.SwitchComms);
            AddSpan(t, chkComms);
            chkNotify = Check("切り替えたときに通知を出す", s.Notify);
            AddSpan(t, chkNotify);
            chkAuto = Check("Windows にサインインしたときに自動で起動する", firstRun || AutoStart.IsEnabled());
            AddSpan(t, chkAuto);

            lblStatus = new Label();
            lblStatus.AutoSize = true;
            lblStatus.Margin = new Padding(3, unit / 2, 3, 3);
            AddSpan(t, lblStatus);
            RefreshStatus();

            LinkLabel lnkLog = new LinkLabel();
            lnkLog.Text = "ログを開く";
            lnkLog.AutoSize = true;
            lnkLog.LinkClicked += delegate { TrayApp.OpenLog(); };
            AddSpan(t, lnkLog);

            FlowLayoutPanel buttons = new FlowLayoutPanel();
            buttons.FlowDirection = FlowDirection.RightToLeft;
            buttons.AutoSize = true;
            buttons.Dock = DockStyle.Fill;
            buttons.WrapContents = false;
            buttons.Margin = new Padding(0, unit / 2, 0, 0);
            Button cancel = Btn("キャンセル", unit);
            cancel.Click += delegate { Close(); };
            Button ok = Btn("保存", unit);
            ok.Click += delegate { Save(); };
            buttons.Controls.Add(cancel);
            buttons.Controls.Add(ok);
            AddSpan(t, buttons);
            AcceptButton = ok;
            CancelButton = cancel;

            Controls.Add(t);
        }

        public void RefreshStatus()
        {
            lblStatus.Text = "現在の状態: " + engine.StatusText + (engine.Paused ? "（一時停止中）" : "");
        }

        void Save()
        {
            Settings s = engine.GetSettings();
            string oldProfile = s.Profile;
            s.Profile = ((Item)cbProfile.SelectedItem).Value;
            s.TargetId = ((Item)cbTarget.SelectedItem).Value;
            s.FallbackId = ((Item)cbFallback.SelectedItem).Value;
            s.SwitchComms = chkComms.Checked;
            s.Notify = chkNotify.Checked;
            engine.UpdateSettings(s);
            try { AutoStart.Set(chkAuto.Checked, scriptPath); }
            catch (Exception e) { MessageBox.Show(this, "自動起動の設定に失敗しました。\n" + e.Message, Text, MessageBoxButtons.OK, MessageBoxIcon.Warning); }
            if (s.Profile != oldProfile)
                MessageBox.Show(this, "対応機種の変更は、アプリを終了して起動し直すと反映されます。", Text, MessageBoxButtons.OK, MessageBoxIcon.Information);
            Close();
        }

        static void AddEndpoints(ComboBox cb, List<Endpoint> eps, string selected)
        {
            int sel = 0;
            foreach (Endpoint e in eps)
            {
                cb.Items.Add(new Item(e.Name, e.Id));
                if (Audio.Same(e.Id, selected)) sel = cb.Items.Count - 1;
            }
            // 保存してある出力先が今は無効なら、選択を消さずに残しておく
            if (!string.IsNullOrEmpty(selected) && sel == 0)
            {
                cb.Items.Add(new Item(Audio.NameOf(selected) + "（現在は使えません）", selected));
                sel = cb.Items.Count - 1;
            }
            cb.SelectedIndex = sel;
        }

        static ComboBox Combo(int unit)
        {
            ComboBox cb = new ComboBox();
            cb.DropDownStyle = ComboBoxStyle.DropDownList;
            cb.Width = unit * 24;
            cb.Margin = new Padding(3, 3, 3, unit / 3);
            return cb;
        }

        static CheckBox Check(string text, bool value)
        {
            CheckBox c = new CheckBox();
            c.Text = text;
            c.Checked = value;
            c.AutoSize = true;
            return c;
        }

        static Button Btn(string text, int unit)
        {
            Button b = new Button();
            b.Text = text;
            b.AutoSize = true;
            b.MinimumSize = new Size(unit * 6, 0);
            return b;
        }

        static void AddRow(TableLayoutPanel t, string label, Control c)
        {
            Label l = new Label();
            l.Text = label;
            l.AutoSize = true;
            l.Anchor = AnchorStyles.Left;
            t.Controls.Add(l);
            t.Controls.Add(c);
        }

        static void AddSpan(TableLayoutPanel t, Control c)
        {
            t.Controls.Add(c);
            t.SetColumnSpan(c, 2);
        }
    }

    // ==================================================================
    // タスクトレイ
    // ==================================================================

    public class TrayApp : ApplicationContext
    {
        readonly Engine engine;
        readonly string scriptPath;
        readonly NotifyIcon tray;
        readonly SynchronizationContext ui;
        readonly Icon iconOn, iconOff, iconPaused;
        readonly ToolStripMenuItem miStatus, miPause;
        SettingsForm form;

        public TrayApp(Settings s, string scriptPath, bool firstRun)
        {
            this.scriptPath = scriptPath;
            ui = new WindowsFormsSynchronizationContext();
            iconOn = MakeIcon(Color.FromArgb(46, 158, 91));
            iconOff = MakeIcon(Color.FromArgb(140, 140, 140));
            iconPaused = MakeIcon(Color.FromArgb(230, 145, 30));
            engine = new Engine(s);

            ContextMenuStrip menu = new ContextMenuStrip();
            miStatus = new ToolStripMenuItem("起動中");
            miStatus.Enabled = false;
            ToolStripMenuItem miSettings = new ToolStripMenuItem("設定を開く", null, delegate { ShowSettings(false); });
            miSettings.Font = new Font(menu.Font, FontStyle.Bold);
            miPause = new ToolStripMenuItem("一時停止", null, delegate { engine.Paused = !engine.Paused; });
            ToolStripMenuItem miLog = new ToolStripMenuItem("ログを開く", null, delegate { OpenLog(); });
            ToolStripMenuItem miExit = new ToolStripMenuItem("終了", null, delegate { Quit(); });
            menu.Items.AddRange(new ToolStripItem[] {
                miStatus, new ToolStripSeparator(), miSettings, miPause, miLog, new ToolStripSeparator(), miExit });

            tray = new NotifyIcon();
            tray.ContextMenuStrip = menu;
            tray.Icon = iconOff;
            tray.Text = "DongleAudioSwitch";
            tray.DoubleClick += delegate { ShowSettings(false); };
            tray.Visible = true;

            engine.Changed += delegate { ui.Post(delegate { UpdateUi(); }, null); };
            engine.Switched += delegate(string m)
            {
                ui.Post(delegate
                {
                    if (engine.GetSettings().Notify) tray.ShowBalloonTip(3000, "DongleAudioSwitch", m, ToolTipIcon.Info);
                }, null);
            };
            engine.Start();
            UpdateUi();
            if (firstRun) ShowSettings(true);
        }

        void UpdateUi()
        {
            bool paused = engine.Paused;
            bool? c = engine.Connected;
            tray.Icon = paused ? iconPaused : (c == true ? iconOn : iconOff);
            string st = engine.StatusText + (paused ? "（一時停止中）" : "");
            miStatus.Text = st;
            miPause.Checked = paused;
            string tip = "DongleAudioSwitch: " + st;
            tray.Text = tip.Length > 63 ? tip.Substring(0, 63) : tip;
            if (form != null && !form.IsDisposed) form.RefreshStatus();
        }

        void ShowSettings(bool firstRun)
        {
            if (form != null && !form.IsDisposed) { form.Activate(); return; }
            form = new SettingsForm(engine, scriptPath, firstRun, iconOn);
            form.Show();
            form.Activate();
        }

        void Quit()
        {
            Log.Write("終了");
            tray.Visible = false;
            tray.Dispose();
            ExitThread();
        }

        public static void OpenLog()
        {
            try
            {
                if (!File.Exists(Log.PathName)) Log.Write("ログを作成");
                Process.Start("notepad.exe", "\"" + Log.PathName + "\"");
            }
            catch { }
        }

        // ヘッドホンの形のアイコンを描く
        static Icon MakeIcon(Color color)
        {
            using (Bitmap b = new Bitmap(32, 32))
            using (Graphics g = Graphics.FromImage(b))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.Clear(Color.Transparent);
                using (Pen p = new Pen(color, 4)) g.DrawArc(p, 5, 4, 22, 22, 180, 180);
                using (SolidBrush br = new SolidBrush(color))
                {
                    g.FillRectangle(br, 3, 15, 8, 13);
                    g.FillRectangle(br, 21, 15, 8, 13);
                }
                return Icon.FromHandle(b.GetHicon());
            }
        }
    }

    public static class App
    {
        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();

        public static void Run(string scriptPath)
        {
            bool created;
            Mutex mutex = new Mutex(true, @"Local\DongleAudioSwitch", out created);
            if (!created)
            {
                MessageBox.Show("DongleAudioSwitch はすでに起動しています。\nタスクトレイのアイコンから設定を開けます。",
                    "DongleAudioSwitch", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            try { SetProcessDPIAware(); } catch { }
            Application.EnableVisualStyles();
            try { Application.SetCompatibleTextRenderingDefault(false); } catch { }

            bool firstRun = !Settings.Exists();
            Settings s = Settings.Load();
            if (firstRun) s.Save();
            // フォルダを移動していても自動起動が切れないよう、起動のたびにパスを更新する
            else if (AutoStart.IsEnabled()) AutoStart.Set(true, scriptPath);

            Application.Run(new TrayApp(s, scriptPath, firstRun));
            GC.KeepAlive(mutex);
        }
    }
}
'@

try {
    Add-Type -TypeDefinition $source -ReferencedAssemblies System.Windows.Forms, System.Drawing
} catch {
    [System.Windows.Forms.MessageBox]::Show("DongleAudioSwitch を起動できませんでした。`n`n" + $_.Exception.Message,
        'DongleAudioSwitch', 'OK', 'Error') | Out-Null
    exit 1
}

if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
    [System.Windows.Forms.MessageBox]::Show('Start.bat から起動してください。', 'DongleAudioSwitch', 'OK', 'Error') | Out-Null
    exit 1
}

[DongleAudioSwitch.App]::Run($PSCommandPath)
