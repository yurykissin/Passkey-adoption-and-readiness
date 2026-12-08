BeforeAll {
    $root = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $root 'scripts/modules/PraCommon.psm1') -Force
    Import-Module (Join-Path $root 'scripts/modules/PraReport.psm1') -Force
}

Describe 'File export progress' {
    BeforeEach {
        Mock Write-Progress -ModuleName PraCommon {}
        Mock Write-PraLog -ModuleName PraReport {}
    }

    It 'shows JSON file progress and preserves exported evidence' {
        $path = Join-Path $TestDrive 'evidence.json'
        Write-PraJson -Value @{ users = @('a', 'b') } -Path $path
        (Get-Content $path -Raw | ConvertFrom-Json).users.Count | Should -Be 2
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $Activity -like 'Exporting JSON:*' -and $Status -eq '1 / 1 files (100%)' -and -not $Completed
        }
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Completed }
    }

    It 'clears a failed JSON export without reporting 100 percent' {
        Mock Set-Content -ModuleName PraCommon { throw 'Disk full' }
        { Write-PraJson -Value @{} -Path (Join-Path $TestDrive 'failed.json') } | Should -Throw '*Disk full*'
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Completed }
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 0 -Exactly -ParameterFilter {
            $PercentComplete -eq 100 -and -not $Completed
        }
    }

    It 'reports every CSV table including empty tables without creating empty exports' {
        $analysis = @{ applications = @(@{ name = 'Synthetic'; sessions = 2 }) }
        Export-PraTables -Analysis $analysis -ReportPath $TestDrive
        (Import-Csv (Join-Path $TestDrive 'applications.csv'))[0].name | Should -Be 'Synthetic'
        Test-Path (Join-Path $TestDrive 'cohorts.csv') | Should -BeFalse
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $Activity -like 'Exporting CSV tables*' -and $Status -like '9 / 9 tables (100%)*' -and -not $Completed
        }
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Completed }
    }

    It 'reports HTML build steps and manifest file counts' {
        $snapshot = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'manifest')).FullName
        $analysis = @{ summary = @{ tenantId = 'synthetic'; generatedUtc = '2026-12-08' } }
        New-PraReport -Analysis $analysis -AssetsPath (Join-Path $root 'assets') `
            -OutputFile (Join-Path $snapshot 'index.html')
        $manifest = New-PraManifest -Snapshot $snapshot
        $manifest.files.Count | Should -Be 1
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $Activity -like 'Exporting HTML report*' -and $Status -eq '3 / 3 steps (100%)' -and -not $Completed
        }
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $Activity -like 'Exporting integrity manifest*' -and $Status -like '1 / 1 files (100%)*' -and -not $Completed
        }
    }
}
