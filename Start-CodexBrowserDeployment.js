var shell = new ActiveXObject("WScript.Shell");
var files = new ActiveXObject("Scripting.FileSystemObject");
var folder = files.GetParentFolderName(WScript.ScriptFullName);
var codexHome = files.GetParentFolderName(folder);
var powershell = shell.ExpandEnvironmentStrings("%SystemRoot%") + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
var script = files.BuildPath(folder, "Invoke-InstalledCodexBrowserCache.ps1");
var command = '"' + powershell + '" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "' +
    script + '" -CodexHome "' + codexHome + '"';

WScript.Quit(shell.Run(command, 0, true));
