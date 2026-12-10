using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Text;
using System.Windows.Forms;

// Single-file portable launcher. The app bundle travels inside this executable as
// `sshairy.payload`; the first launch unpacks it under LocalApplicationData and later
// launches reuse that copy, so startup stays fast and the payload is never re-extracted.
// That copy is only the program; user data lives in `sshairy-data` beside this launcher.
internal static class PortableLauncher
{
    [STAThread]
    private static int Main(string[] args)
    {
        try
        {
            var assembly = Assembly.GetExecutingAssembly();
            var attribute = (AssemblyInformationalVersionAttribute)Attribute.GetCustomAttribute(
                assembly,
                typeof(AssemblyInformationalVersionAttribute));
            var version = attribute == null ? "0" : attribute.InformationalVersion;
            var architecture = (Environment.GetEnvironmentVariable("PROCESSOR_ARCHITECTURE") ?? "unknown").ToLowerInvariant();
            // Repeated builds can share a version, so the payload hash keeps their caches apart.
            var cache = version + "-" + architecture + "-" + BuildInfo.PayloadHash.Substring(0, 12);
            var portableBase = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "sshairy",
                "portable");
            var root = Path.Combine(portableBase, cache);
            var executable = Path.Combine(root, "sshairy.exe");
            var extractOnly = args.Length == 1 && args[0] == "--extract-only";
            var updatedExecutable = extractOnly ? null : ResolveUpdatedExecutable(portableBase, version);
            if (updatedExecutable != null)
            {
                executable = updatedExecutable;
                root = Path.GetDirectoryName(executable) ?? root;
            }
            else if (!File.Exists(executable))
            {
                if (Directory.Exists(root)) Directory.Delete(root, true);
                using (var payload = assembly.GetManifestResourceStream("sshairy.payload"))
                {
                    if (payload == null) throw new InvalidOperationException("The portable payload is missing.");
                    Extract(payload, root);
                }
            }
            if (extractOnly) return 0;
            // The app keeps its data beside this launcher (docs/DATA_DIRECTORY.md); restarts inherit the variable.
            // Windows pins the unpacked exe, so the window also learns this launcher and pins that instead.
            var start = new ProcessStartInfo(executable) { UseShellExecute = false, WorkingDirectory = root };
            var launcherPath = Path.GetFullPath(Application.ExecutablePath);
            start.EnvironmentVariables["SSHAIRY_PORTABLE_ROOT"] = Path.GetDirectoryName(launcherPath);
            start.EnvironmentVariables["SSHAIRY_PORTABLE_EXE"] = launcherPath;
            if (args.Length > 0)
            {
                var arguments = new StringBuilder();
                foreach (var argument in args)
                {
                    if (arguments.Length > 0) arguments.Append(' ');
                    arguments.Append(Quote(argument));
                }
                start.Arguments = arguments.ToString();
            }
            Process.Start(start);
            return 0;
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, "Sshairy", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    /// Follows `latest.txt` written by the in-app updater when it names a strictly newer copy inside [portableBase].
    private static string ResolveUpdatedExecutable(string portableBase, string currentVersion)
    {
        try
        {
            var pointer = Path.Combine(portableBase, "latest.txt");
            if (!File.Exists(pointer)) return null;
            var lines = File.ReadAllLines(pointer);
            if (lines.Length < 2) return null;
            var targetVersion = lines[0].Trim();
            var targetExe = lines[1].Trim();
            if (!IsNewerVersion(targetVersion, currentVersion) || string.IsNullOrEmpty(targetExe)) return null;
            var baseFull = Path.GetFullPath(portableBase).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) + Path.DirectorySeparatorChar;
            var exeFull = Path.GetFullPath(targetExe);
            if (!exeFull.StartsWith(baseFull, StringComparison.OrdinalIgnoreCase)) return null;
            if (!string.Equals(Path.GetFileName(exeFull), "sshairy.exe", StringComparison.OrdinalIgnoreCase)) return null;
            return File.Exists(exeFull) ? exeFull : null;
        }
        catch
        {
            return null;
        }
    }

    private static bool IsNewerVersion(string candidate, string current)
    {
        var a = ParseVersion(candidate);
        var b = ParseVersion(current);
        if (a == null || b == null) return false;
        var length = Math.Max(a.Length, b.Length);
        for (var i = 0; i < length; i++)
        {
            var x = i < a.Length ? a[i] : 0;
            var y = i < b.Length ? b[i] : 0;
            if (x != y) return x > y;
        }
        return false;
    }

    private static int[] ParseVersion(string raw)
    {
        if (string.IsNullOrEmpty(raw)) return null;
        var core = raw.Trim();
        if (core.StartsWith("v", StringComparison.OrdinalIgnoreCase)) core = core.Substring(1);
        var cut = core.IndexOfAny(new[] { '-', '+' });
        if (cut >= 0) core = core.Substring(0, cut);
        if (core.Length == 0) return null;
        var parts = core.Split('.');
        var numbers = new int[parts.Length];
        for (var i = 0; i < parts.Length; i++)
        {
            if (!int.TryParse(parts[i], out numbers[i]) || numbers[i] < 0) return null;
        }
        return numbers;
    }

    private static void Extract(Stream payload, string root)
    {
        var parent = Path.GetDirectoryName(root);
        if (parent != null) Directory.CreateDirectory(parent);
        var pending = root + ".new";
        if (Directory.Exists(pending)) Directory.Delete(pending, true);
        using (var archive = new ZipArchive(payload, ZipArchiveMode.Read))
        {
            archive.ExtractToDirectory(pending);
        }
        if (Directory.Exists(root))
        {
            // A second launch finished the same extraction first; keep that copy.
            Directory.Delete(pending, true);
        }
        else
        {
            Directory.Move(pending, root);
        }
    }

    // Windows command-line quoting, including trailing backslashes before a quote.
    private static string Quote(string value)
    {
        if (value.Length > 0 && value.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return value;
        var result = new StringBuilder("\"");
        var backslashes = 0;
        foreach (var character in value)
        {
            if (character == '\\')
            {
                backslashes++;
                continue;
            }
            if (character == '"') result.Append('\\', backslashes * 2 + 1);
            else result.Append('\\', backslashes);
            backslashes = 0;
            result.Append(character);
        }
        result.Append('\\', backslashes * 2);
        result.Append('"');
        return result.ToString();
    }
}
