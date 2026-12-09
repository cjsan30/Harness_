# Loaded by dispatch_seed_plan.ps1. Promotion of passing seed assignments into dev and the main approval candidate.
# Reads the dispatcher's script variables: $KeepMergedAssignmentBranches, $gitConfig, $promotionQueue, $rootDir.
function Invoke-HarnessScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptName,
        [string[]]$Arguments = @(),
        [string]$GitWorkspaceRoot = "",
        [switch]$AllowFailure
    )

    $scriptPath = Join-Path $PSScriptRoot $ScriptName
    $previousHarnessRoot = [Environment]::GetEnvironmentVariable("CODEX_HARNESS_ROOT")
    $previousGitWorkspace = [Environment]::GetEnvironmentVariable("CODEX_GIT_WORKSPACE_ROOT")
    try {
        [Environment]::SetEnvironmentVariable("CODEX_HARNESS_ROOT", $rootDir)
        if ([string]::IsNullOrWhiteSpace($GitWorkspaceRoot)) {
            [Environment]::SetEnvironmentVariable("CODEX_GIT_WORKSPACE_ROOT", $null)
        } else {
            [Environment]::SetEnvironmentVariable("CODEX_GIT_WORKSPACE_ROOT", $GitWorkspaceRoot)
        }

        $invokeResult = Invoke-HarnessPowerShellFile -FilePath $scriptPath -Arguments $Arguments -AllowFailure:$AllowFailure
        $text = $invokeResult.Output
        $exitCode = $invokeResult.ExitCode
    } finally {
        [Environment]::SetEnvironmentVariable("CODEX_HARNESS_ROOT", $previousHarnessRoot)
        [Environment]::SetEnvironmentVariable("CODEX_GIT_WORKSPACE_ROOT", $previousGitWorkspace)
    }

    if (-not $AllowFailure -and $exitCode -ne 0) {
        throw "script failed: $ScriptName`n$text"
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Success = ($exitCode -eq 0)
        Output = $text
    }
}

function Invoke-InWorkspace {
    param(
        [Parameter(Mandatory = $true)]
        [string]$GitWorkspaceRoot,
        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock
    )

    $previousHarnessRoot = [Environment]::GetEnvironmentVariable("CODEX_HARNESS_ROOT")
    $previousGitWorkspace = [Environment]::GetEnvironmentVariable("CODEX_GIT_WORKSPACE_ROOT")
    try {
        [Environment]::SetEnvironmentVariable("CODEX_HARNESS_ROOT", $rootDir)
        [Environment]::SetEnvironmentVariable("CODEX_GIT_WORKSPACE_ROOT", $GitWorkspaceRoot)
        return (& $ScriptBlock)
    } finally {
        [Environment]::SetEnvironmentVariable("CODEX_HARNESS_ROOT", $previousHarnessRoot)
        [Environment]::SetEnvironmentVariable("CODEX_GIT_WORKSPACE_ROOT", $previousGitWorkspace)
    }
}

function Finalize-FeatureBranchForSeedAssignment {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Owner,
        [Parameter(Mandatory = $true)]
        [string]$AssignmentId,
        [Parameter(Mandatory = $true)]
        [string]$FeatureBranch
    )

    if (Test-AssignmentWorkerUnsettled $rootDir $AssignmentId) { throw 'unresolved worker prevents feature finalization' }
    $completionFile=Join-Path (Get-AssignmentDirectories $rootDir $Owner).Done ($AssignmentId+'__pass.md')
    Assert-AssignmentCompletionEvidence $rootDir $Owner $AssignmentId ([IO.File]::ReadAllText($completionFile)) | Out-Null
    $worktreeContext = Ensure-GitAssignmentWorktree -RootDir $rootDir -Owner $Owner -AssignmentId $AssignmentId
    $worktreePath = $worktreeContext.WorktreePath
    $baseBranch = Get-GitAssignmentBaseBranch -RootDir $rootDir

    $analysis = Invoke-InWorkspace -GitWorkspaceRoot $worktreePath -ScriptBlock {
        Get-GitStatusAnalysis -RootDir $rootDir
    }
    if ($analysis.HasConflicts) {
        throw "feature branch has merge conflicts and cannot be promoted: $FeatureBranch"
    }

    $hasWorkingChanges = $analysis.HasStagedChanges -or $analysis.HasUnstagedChanges -or $analysis.HasUntrackedChanges
    if ($hasWorkingChanges) {
        Invoke-InWorkspace -GitWorkspaceRoot $worktreePath -ScriptBlock {
            Invoke-GitCommand -RootDir $rootDir -Arguments @("add", "-A") | Out-Null
        } | Out-Null

        $postAdd = Invoke-InWorkspace -GitWorkspaceRoot $worktreePath -ScriptBlock {
            Get-GitStatusAnalysis -RootDir $rootDir
        }
        if ($postAdd.HasConflicts -or $postAdd.HasUntrackedChanges -or $postAdd.HasUnstagedChanges -or -not $postAdd.HasStagedChanges) {
            throw "feature branch could not be sealed for commit: $FeatureBranch"
        }

        Invoke-HarnessScript -ScriptName "run_git_gate.ps1" -Arguments @("-Stage", "feature", "-Owner", $Owner, "-RepositoryRoot", $rootDir) -GitWorkspaceRoot $worktreePath | Out-Null
        Invoke-InWorkspace -GitWorkspaceRoot $worktreePath -ScriptBlock {
            Invoke-GitCommand -RootDir $rootDir -Arguments @("commit", "-m", ("seed(" + $Owner + "): " + $AssignmentId)) | Out-Null
        } | Out-Null
    } else {
        $featureHead = Invoke-InWorkspace -GitWorkspaceRoot $worktreePath -ScriptBlock {
            Get-GitHeadCommit -RootDir $rootDir
        }
        $baseHead = Get-GitBranchCommit -RootDir $rootDir -BranchName $baseBranch
        if ([string]::IsNullOrWhiteSpace($featureHead) -or $featureHead -eq $baseHead) {
            throw "assignment completed without promotable changes on $FeatureBranch"
        }

        Invoke-HarnessScript -ScriptName "run_git_gate.ps1" -Arguments @("-Stage", "feature", "-Owner", $Owner, "-AllowCommittedHead", "-RepositoryRoot", $rootDir) -GitWorkspaceRoot $worktreePath | Out-Null
    }

    # Staging/committing changes the evidence binding even when bytes are the
    # same. Execute validation again against the final committed candidate.
    Invoke-HarnessScript -ScriptName 'complete_assignment.ps1' -Arguments @('-Agent',$Owner,'-AssignmentId',$AssignmentId,'-Result','pass','-Revalidate') -GitWorkspaceRoot $worktreePath | Out-Null
    return $worktreePath
}

function Merge-FeatureBranchIntoDev {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Owner,
        [Parameter(Mandatory = $true)]
        [string]$AssignmentId,
        [Parameter(Mandatory = $true)]
        [string]$FeatureBranch
    )

    $featureWorktree = Finalize-FeatureBranchForSeedAssignment -Owner $Owner -AssignmentId $AssignmentId -FeatureBranch $FeatureBranch
    Invoke-HarnessScript -ScriptName "run_git_gate.ps1" -Arguments @("-Stage", "integration", "-RepositoryRoot", $rootDir) -GitWorkspaceRoot $featureWorktree | Out-Null
    Assert-AssignmentCompletionEvidence $rootDir $Owner $AssignmentId ([IO.File]::ReadAllText((Join-Path (Get-AssignmentDirectories $rootDir $Owner).Done ($AssignmentId+'__pass.md')))) | Out-Null
    Invoke-HarnessScript -ScriptName "authorize_branch_promotion.ps1" -Arguments @("-SourceBranch", $FeatureBranch, "-TargetBranch", $gitConfig.DevBranch, "-AuthorizedBy", "seed-handoff", "-RepositoryRoot", $rootDir) | Out-Null

    $devWorktreePath = Get-GitManagedWorktreePath -RootDir $rootDir -Category "system" -Token "dev"
    $devContext = Ensure-GitBranchWorktree -RootDir $rootDir -BranchName $gitConfig.DevBranch -WorktreePath $devWorktreePath -BaseBranch $gitConfig.MainBranch
    $devStatus = Invoke-InWorkspace -GitWorkspaceRoot $devContext.WorktreePath -ScriptBlock {
        Get-GitStatusAnalysis -RootDir $rootDir
    }
    if ($devStatus.Lines.Count -gt 0) {
        throw "dev worktree is not clean and cannot accept an automated merge: $($devContext.WorktreePath)"
    }

    $mergeResult = $null
    try {
        $mergeResult = Invoke-InWorkspace -GitWorkspaceRoot $devContext.WorktreePath -ScriptBlock {
            $previousPendingSourceBranch = [Environment]::GetEnvironmentVariable("CODEX_PENDING_MERGE_SOURCE_BRANCH")
            $previousPendingSourceHead = [Environment]::GetEnvironmentVariable("CODEX_PENDING_MERGE_SOURCE_HEAD")
            try {
                [Environment]::SetEnvironmentVariable("CODEX_PENDING_MERGE_SOURCE_BRANCH", $FeatureBranch)
                [Environment]::SetEnvironmentVariable("CODEX_PENDING_MERGE_SOURCE_HEAD", (Get-GitBranchCommit -RootDir $rootDir -BranchName $FeatureBranch))
                Invoke-GitCommand -RootDir $rootDir -Arguments @("merge", "--no-ff", "--no-edit", $FeatureBranch) -AllowFailure
            } finally {
                [Environment]::SetEnvironmentVariable("CODEX_PENDING_MERGE_SOURCE_BRANCH", $previousPendingSourceBranch)
                [Environment]::SetEnvironmentVariable("CODEX_PENDING_MERGE_SOURCE_HEAD", $previousPendingSourceHead)
            }
        }
        if (-not $mergeResult.Success) {
            throw "merge into dev failed for $FeatureBranch`n$($mergeResult.Output)"
        }
    } catch {
        Invoke-InWorkspace -GitWorkspaceRoot $devContext.WorktreePath -ScriptBlock {
            $mergeHead = Get-GitMergeHeadCommit -RootDir $rootDir
            if (-not [string]::IsNullOrWhiteSpace($mergeHead)) {
                Invoke-GitCommand -RootDir $rootDir -Arguments @("merge", "--abort") -AllowFailure | Out-Null
            }
        } | Out-Null
        throw
    }

    return $devContext.WorktreePath
}

# True when an earlier run already promoted this assignment: the workflow state has
# an authorized dev promotion for the branch and that source head is in dev.
function Test-SeedAssignmentPromoted {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FeatureBranch
    )

    $statePath = Get-GitWorkflowResolvedPath -RootDir $rootDir -Name "state_file"
    if (-not (Test-Path -LiteralPath $statePath)) {
        return $false
    }

    $state = [IO.File]::ReadAllText($statePath) | ConvertFrom-Json
    foreach ($promotion in @($state.promotions)) {
        if ($null -eq $promotion -or [string]$promotion.status -ne "authorized") { continue }
        if ([string]$promotion.source_branch -cne $FeatureBranch -or [string]$promotion.target_branch -cne $gitConfig.DevBranch) { continue }
        $contained = Invoke-HarnessProcess -Executable "git" -Arguments @("-C", $rootDir, "merge-base", "--is-ancestor", [string]$promotion.source_head, $gitConfig.DevBranch) -AllowFailure
        if ($contained.Success) {
            return $true
        }
    }

    return $false
}

# Removes the assignment worktree and local branch once the branch is contained in
# dev. Never forces a dirty worktree away; returns a note for the summary instead.
function Remove-MergedSeedAssignmentBranch {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Owner,
        [Parameter(Mandatory = $true)]
        [string]$AssignmentId,
        [Parameter(Mandatory = $true)]
        [string]$FeatureBranch
    )

    $featureHead = Get-GitBranchCommit -RootDir $rootDir -BranchName $FeatureBranch
    if ([string]::IsNullOrWhiteSpace($featureHead)) {
        return "branch already removed"
    }

    $contained = Invoke-HarnessProcess -Executable "git" -Arguments @("-C", $rootDir, "merge-base", "--is-ancestor", $featureHead, $gitConfig.DevBranch) -AllowFailure
    if (-not $contained.Success) {
        return "kept: branch is not contained in $($gitConfig.DevBranch)"
    }

    $worktreePath = Get-GitAssignmentWorktreePath -RootDir $rootDir -Owner $Owner -AssignmentId $AssignmentId
    if (Test-Path -LiteralPath $worktreePath) {
        $removed = Invoke-HarnessProcess -Executable "git" -Arguments @("-C", $rootDir, "worktree", "remove", $worktreePath) -AllowFailure
        if (-not $removed.Success) {
            return "kept: worktree could not be removed cleanly ($worktreePath)"
        }
    }

    # Ancestry was checked above; -D only skips git's "merged into current HEAD" check,
    # because the main checkout's HEAD is usually not dev.
    $deleted = Invoke-HarnessProcess -Executable "git" -Arguments @("-C", $rootDir, "branch", "-D", $FeatureBranch) -AllowFailure
    if (-not $deleted.Success) {
        return "kept branch: $($deleted.Output)"
    }

    return "removed worktree and branch"
}

# Promote a passing assignment into dev right away so the next serial assignment,
# which starts from dev, sees this work.
function Invoke-SeedAssignmentPromotion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Owner,
        [Parameter(Mandatory = $true)]
        [string]$AssignmentId,
        [Parameter(Mandatory = $true)]
        [string]$FeatureBranch
    )

    Merge-FeatureBranchIntoDev -Owner $Owner -AssignmentId $AssignmentId -FeatureBranch $FeatureBranch | Out-Null
    $cleanup = "kept by -KeepMergedAssignmentBranches"
    if (-not $KeepMergedAssignmentBranches) {
        $cleanup = Remove-MergedSeedAssignmentBranch -Owner $Owner -AssignmentId $AssignmentId -FeatureBranch $FeatureBranch
    }

    $promotionQueue.Add([pscustomobject]@{
        Owner = $Owner
        AssignmentId = $AssignmentId
        FeatureBranch = $FeatureBranch
        Cleanup = $cleanup
    }) | Out-Null
}

# Automatic promotion merges into the worktree that has dev checked out, which may be
# the main checkout. A dirty one would only fail after the worker spent tokens, so the
# run checks it before any worker starts.
function Assert-SeedDevCheckoutReady {
    $devRecord = @(Get-GitWorktreeRecords -RootDir $rootDir | Where-Object { $_.BranchName -eq $gitConfig.DevBranch }) | Select-Object -First 1
    if ($null -eq $devRecord) {
        return
    }

    $devPath = [System.IO.Path]::GetFullPath($devRecord.WorktreePath)
    $devStatus = Invoke-InWorkspace -GitWorkspaceRoot $devPath -ScriptBlock {
        Get-GitStatusAnalysis -RootDir $rootDir
    }
    if ($devStatus.Lines.Count -gt 0) {
        throw ("$($gitConfig.DevBranch) is checked out at $devPath with uncommitted or untracked changes; automatic promotion merges there. " +
            "Commit, move, or ignore them before the run, or use -SkipAutoAdvanceGit.`n" + ($devStatus.Lines -join [Environment]::NewLine))
    }
}

function Prepare-MainApprovalCandidate {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PlanId
    )

    $devWorktreePath = Get-GitManagedWorktreePath -RootDir $rootDir -Category "system" -Token "dev"
    $devContext = Ensure-GitBranchWorktree -RootDir $rootDir -BranchName $gitConfig.DevBranch -WorktreePath $devWorktreePath -BaseBranch $gitConfig.MainBranch
    $candidateToken = Get-GitSafeBranchToken -Value ($PlanId + "-" + (Get-Date -Format "yyyyMMdd_HHmmss"))
    $testBranch = $gitConfig.TestBranchPrefix + $candidateToken
    $testWorktreePath = Get-GitManagedWorktreePath -RootDir $rootDir -Category "system" -Token ("test_" + $candidateToken)
    $testContext = Ensure-GitBranchWorktree -RootDir $rootDir -BranchName $testBranch -WorktreePath $testWorktreePath -BaseBranch $gitConfig.DevBranch

    Invoke-HarnessScript -ScriptName "run_git_gate.ps1" -Arguments @("-Stage", "final", "-RepositoryRoot", $rootDir) -GitWorkspaceRoot $testContext.WorktreePath | Out-Null
    $approvalResult = Invoke-HarnessScript -ScriptName "request_main_merge_approval.ps1" -Arguments @("-SourceBranch", $testBranch, "-Requester", "seed-handoff", "-Reason", ("Automatic seed pipeline candidate for plan " + $PlanId), "-RepositoryRoot", $rootDir)
    $approvalId = ""
    foreach ($line in @($approvalResult.Output -split "\r?\n")) {
        if ($line -like "approval_id:*") {
            $approvalId = $line.Substring("approval_id:".Length).Trim()
            break
        }
    }

    return [pscustomobject]@{
        TestBranch = $testBranch
        TestWorktreePath = $testContext.WorktreePath
        ApprovalId = $approvalId
        ApprovalOutput = $approvalResult.Output
    }
}
