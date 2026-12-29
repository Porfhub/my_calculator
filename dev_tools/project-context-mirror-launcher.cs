using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

internal static class ProjectContextMirrorLauncher
{
    private static int Main(string[] args)
    {
        var startInfo = new ProcessStartInfo
        {
            FileName = Path.Combine(Environment.SystemDirectory,
                @"WindowsPowerShell\v1.0\powershell.exe"),
            Arguments = string.Join(" ", args.Select(QuoteArgument)),
            UseShellExecute = false,
            CreateNoWindow = true
        };

        try
        {
            using (var child = Process.Start(startInfo))
            {
                child.WaitForExit();
                return child.ExitCode;
            }
        }
        catch (Win32Exception error)
        {
            // Report launch failures to Task Scheduler as HRESULT_FROM_WIN32.
            return unchecked((int)(0x80070000u | ((uint)error.NativeErrorCode & 0xFFFFu)));
        }
    }

    private static string QuoteArgument(string value)
    {
        // Windows treats backslashes before an embedded or closing quote specially.
        var escaped = Regex.Replace(value, @"(\\*)""", "$1$1\\\"");
        return "\"" + Regex.Replace(escaped, @"\\+\z", "$0$0") + "\"";
    }
}
