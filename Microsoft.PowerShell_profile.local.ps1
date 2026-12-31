Set-Variable -Name PsmuxWorkspace -Scope Local -Value @{
    EnableSessionRestore = $true
    EnableCodexResume    = $true
    MainToolsPath      = 'G:\Mon Drive\Tools'
    CodexWorkspacePath = 'C:\codex'
    GDrivePath         = 'G:\Mon Drive'
}

Set-Variable -Name FavoriteLocations -Scope Local -Value @(
    [pscustomobject]@{ Id = 1; Alias = 'todo'; Path = [IO.Path]::Join($HOME, 'Desktop', 'TODO') }
    [pscustomobject]@{ Id = 2; Alias = 'temp'; Path = 'C:\temp' }
    [pscustomobject]@{ Id = 3; Alias = 'drive'; Path = $PsmuxWorkspace.GDrivePath }
    [pscustomobject]@{ Id = 4; Alias = 'grade'; Path = [IO.Path]::Join($PsmuxWorkspace.MainToolsPath, 'topgrade') }
    [pscustomobject]@{ Id = 5; Alias = 'jd'; Path = 'C:\temp\jDownloader' }
)
