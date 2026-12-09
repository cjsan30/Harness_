# Loaded by dispatch_seed_plan.ps1. Seed assignment lookup in the queue and dispatch log entries.
# Reads the dispatcher's script variables: $assignmentsRoot, $dispatchLog, $rootDir, $seedDispatchLog.
function Get-ExistingSeedAssignmentState {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PlanId,
        [Parameter(Mandatory = $true)]
        [string]$TaskKey
    )

    if (-not (Test-Path -LiteralPath $assignmentsRoot)) {
        return [pscustomobject]@{
            Pending = $null
            Passed = $null
            Failed = $null
        }
    }

    $pending = $null
    $passed = $null
    $failed = $null
    $matches = Get-ChildItem -LiteralPath $assignmentsRoot -Recurse -Filter '*.md' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending
    foreach ($file in $matches) {
        $content = Get-Content -LiteralPath $file.FullName
        if ((Get-MarkdownValue -Content $content -Key "source_plan_id") -ne $PlanId) {
            continue
        }
        if ((Get-MarkdownValue -Content $content -Key "seed_task_key") -ne $TaskKey) {
            continue
        }

        if ((Split-Path -Leaf $file.DirectoryName) -ne "done") {
            if ($null -eq $pending) {
                $pending = $file
            }
            continue
        }

        $result = Get-MarkdownValue -Content $content -Key "result"
        if ($result -eq "pass" -and $null -eq $passed) {
            $evidenceOwner=Split-Path -Leaf (Split-Path -Parent $file.DirectoryName)
            $evidenceId=$file.BaseName -replace '__pass$',''
            Assert-AssignmentCompletionEvidence $rootDir $evidenceOwner $evidenceId ([IO.File]::ReadAllText($file.FullName)) | Out-Null
            $passed = $file
        } elseif ($result -eq "fail" -and $null -eq $failed) {
            $failed = $file
        }
    }

    return [pscustomobject]@{
        Pending = $pending
        Passed = $passed
        Failed = $failed
    }
}

function Append-DispatchLogEntries {
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        $Entry
    )

    $entryText = [string]$Entry
    if ([string]::IsNullOrWhiteSpace($entryText)) {
        return
    }

    Append-Utf8File -Path $seedDispatchLog -Content $entryText
    Append-Utf8File -Path $dispatchLog -Content $entryText
}

function Get-AssignmentLifecycleRecord {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Owner,
        [Parameter(Mandatory = $true)]
        [string]$AssignmentId
    )

    $ownerDirs = Get-AssignmentDirectories -RootDir $rootDir -Owner $Owner
    $doneFile = Get-ChildItem -LiteralPath $ownerDirs.Done -File -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -like ($AssignmentId + "__*") } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($null -ne $doneFile) {
        $doneContent = Get-Content -Encoding UTF8 -LiteralPath $doneFile.FullName
        if((Get-MarkdownValue $doneContent 'result') -eq 'pass'){
            Assert-AssignmentCompletionEvidence $rootDir $Owner $AssignmentId ([IO.File]::ReadAllText($doneFile.FullName)) | Out-Null
        }
        return [pscustomobject]@{
            State = "done"
            Result = Get-MarkdownValue -Content $doneContent -Key "result"
            File = $doneFile.FullName
            Content = $doneContent
        }
    }

    $inProgressFile = Get-ChildItem -LiteralPath $ownerDirs.InProgress -File -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -eq $AssignmentId } |
        Select-Object -First 1
    if ($null -ne $inProgressFile) {
        return [pscustomobject]@{
            State = "in_progress"
            Result = "pending"
            File = $inProgressFile.FullName
            Content = Get-Content -LiteralPath $inProgressFile.FullName
        }
    }

    $inboxFile = Get-ChildItem -LiteralPath $ownerDirs.Inbox -File -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -eq $AssignmentId } |
        Select-Object -First 1
    if ($null -ne $inboxFile) {
        return [pscustomobject]@{
            State = "inbox"
            Result = "pending"
            File = $inboxFile.FullName
            Content = Get-Content -LiteralPath $inboxFile.FullName
        }
    }

    return [pscustomobject]@{
        State = "missing"
        Result = "unknown"
        File = ""
        Content = @()
    }
}
