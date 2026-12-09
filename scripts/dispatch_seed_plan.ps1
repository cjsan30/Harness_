# Unknown options must fail: a mistyped switch (for example -Preview) would otherwise start a paid run.
[CmdletBinding()]
param(
    [switch]$InvokeCodex,
    [switch]$Ephemeral,
    [string]$Model,
    [switch]$DryRun,
    [switch]$PreflightOnly,
    [switch]$Resume,
    [int]$MaxWorkerAttempts = 3,
    # Wait before retrying an attempt that failed on a temporary provider outage or rate limit.
    [int]$ProviderRetryDelaySeconds = 60,
    [int]$StaleAfterSeconds = 7200,
    [switch]$StopOnWorkerFailure,
    [switch]$SkipAutoAdvanceGit,
    # Keep merged assignment worktrees and local branches instead of removing them.
    [switch]$KeepMergedAssignmentBranches,
    [string]$PlanFile
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "harness_common.ps1")
. (Join-Path $PSScriptRoot "git_workflow_common.ps1")

$rootDir = Get-HarnessRoot -ScriptDirectory $PSScriptRoot
$seedPlansDir = Get-HarnessConfiguredPath -RootDir $rootDir -Name "seed_plans" -FallbackRelativePath "harness/reports/seed_plans"
$seedDispatchLog = Get-HarnessConfiguredPath -RootDir $rootDir -Name "seed_dispatch_log" -FallbackRelativePath "harness/reports/seed_dispatch_log.md"
$dispatchLog = Get-HarnessConfiguredPath -RootDir $rootDir -Name "dispatch_log" -FallbackRelativePath "harness/reports/dispatch_log.md"
$assignmentsRoot = Get-HarnessConfiguredPath -RootDir $rootDir -Name "assignments_root" -FallbackRelativePath "harness/assignments"
$dispatchPackets = Get-HarnessConfiguredPath -RootDir $rootDir -Name "dispatch_packets" -FallbackRelativePath "harness/reports/dispatch_packets"
$agentRunsDir = Get-HarnessConfiguredPath -RootDir $rootDir -Name "agent_runs" -FallbackRelativePath "harness/reports/agent_runs"
$assignmentLog = Get-HarnessConfiguredPath -RootDir $rootDir -Name "assignment_log" -FallbackRelativePath "harness/reports/assignment_log.md"
$lockRoot = Get-HarnessLockRoot -RootDir $rootDir
$gitConfig = Get-GitWorkflowConfig -RootDir $rootDir

if ($MaxWorkerAttempts -lt 1) {
    throw "MaxWorkerAttempts must be at least 1"
}
if ($ProviderRetryDelaySeconds -lt 0) {
    throw "ProviderRetryDelaySeconds must not be negative"
}
$providerRetryLimit = 2
# Declared environment repairs per assignment in one run before the plan stops.
$environmentRepairLimit = 2
if ($StaleAfterSeconds -lt 1) {
    throw "StaleAfterSeconds must be at least 1"
}

Ensure-HarnessDirectory -Path $seedPlansDir
Ensure-HarnessDirectory -Path $dispatchPackets

if (-not (Test-Path -LiteralPath $seedDispatchLog)) {
    Write-Utf8File -Path $seedDispatchLog -Content "# Seed Dispatch Log`n`n## Entries`n"
}
if (-not (Test-Path -LiteralPath $dispatchLog)) {
    Write-Utf8File -Path $dispatchLog -Content "# Dispatch Log`n`n## Entries`n"
}

# Split by responsibility (R4). These modules read the dispatcher's script variables above.
. (Join-Path $PSScriptRoot 'seed_plan.ps1')
. (Join-Path $PSScriptRoot 'seed_assignment.ps1')
. (Join-Path $PSScriptRoot 'seed_retry.ps1')
. (Join-Path $PSScriptRoot 'seed_promotion.ps1')

$planPath = Resolve-SeedPlanPath -RequestedPlanFile $PlanFile
if ([string]::IsNullOrWhiteSpace($planPath)) {
    Write-Output "no seed plan found"
    exit 0
}

$planContent = Get-Content -LiteralPath $planPath
$planId = Get-MarkdownValue -Content $planContent -Key "plan_id"
if ([string]::IsNullOrWhiteSpace($planId)) {
    $planId = [System.IO.Path]::GetFileNameWithoutExtension($planPath)
}
$planId = Get-GitSafeBranchToken -Value $planId
$dispatchMode = Get-MarkdownValue -Content $planContent -Key "dispatch_mode"
if ([string]::IsNullOrWhiteSpace($dispatchMode)) {
    $dispatchMode = "serial"
}
if ($dispatchMode -ne "serial") {
    throw "unsupported dispatch_mode '$dispatchMode'; only 'serial' is currently supported"
}
$planSummary = Get-MarkdownValue -Content $planContent -Key "summary"
$assignmentBlocks = Get-SeedAssignmentBlocks -Content $planContent
if ($assignmentBlocks.Count -eq 0) {
    throw "seed plan does not contain any '## Assignment' blocks: $planPath"
}

$owners = Get-ProjectObjectProperty -Object (Get-ProjectProfile -RootDir $rootDir) -Name "owners"
$dispatchLock = Acquire-HarnessLock -LockRoot $lockRoot -LockName ("seed_dispatch_" + $planId) -MaxAgeSeconds 1800
if ($null -eq $dispatchLock) {
    Write-Output "seed dispatch lock is already held for plan: $planId"
    exit 0
}

if ($InvokeCodex -and -not $DryRun -and -not $PreflightOnly -and -not $SkipAutoAdvanceGit) {
    try {
        Assert-SeedDevCheckoutReady
    } catch {
        Release-HarnessLock $dispatchLock
        throw
    }
}

$summaryFile = Join-Path $seedPlansDir ($planId + "__dispatch_summary.md")
$resultRows = New-Object System.Collections.Generic.List[object]
$promotionQueue = New-Object System.Collections.Generic.List[object]
$overallStatus = "pass"
$failureMessage = ""
$stopKind = "none"
$stopReason = ""
$stopAssignmentId = ""
$gitAdvanceStatus = "not-run"
$gitAdvanceFailure = ""
$approvalCandidate = $null
$relativePlanPath = Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $planPath
$invokeMode = if ($PreflightOnly) { "preflight" } elseif ($DryRun) { "dry_run" } elseif ($InvokeCodex) { "live" } else { "create_only" }

try {
    if ($InvokeCodex -and -not $DryRun -and -not $PreflightOnly) {
        # Check declared tools before any worker spends tokens; declared repairs run here.
        $readiness = Get-HarnessEnvironmentReadiness $rootDir -Repair
        foreach ($item in @($readiness.requirements | Where-Object { $_.state -eq 'repaired' })) { Write-Output "environment repaired: $($item.id): $($item.message)" }
        if ($readiness.status -eq "undeclared") {
            Write-Output "warning: the profile declares no environment requirements; tool problems will stop the run instead of being repaired"
        }
        if ($readiness.status -eq "blocked") {
            $stopKind = "needs_operator"
            $stopReason = "environment not ready before any worker launch: " + ((@($readiness.requirements | Where-Object { $_.state -notin @('ok','repaired') }) | ForEach-Object { "$($_.id) ($($_.state)): $($_.message)" }) -join "; ")
            throw $stopReason
        }
    }
    foreach ($block in $assignmentBlocks) {
        $definition = Get-SeedAssignmentDefinition -Block $block
        if ([string]::IsNullOrWhiteSpace($definition.Owner)) {
            throw "seed assignment block $($definition.Index) is missing owner"
        }
        if ([string]::IsNullOrWhiteSpace($definition.Title)) {
            throw "seed assignment block $($definition.Index) is missing title"
        }

        $ownerConfig = Get-ProjectObjectProperty -Object $owners -Name $definition.Owner
        if ($null -eq $ownerConfig) {
            throw "seed assignment block $($definition.Index) references an unknown owner: $($definition.Owner)"
        }

        $handoffContext = Get-OwnerHandoffContext -Owner $definition.Owner -RootDir $rootDir
        $workArea = $definition.WorkArea
        if ([string]::IsNullOrWhiteSpace($workArea)) {
            $workArea = $handoffContext.WorkArea
        } elseif ($workArea -ne "project-wide") {
            $workArea = Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath (
                Resolve-ProjectPath -RootDir $rootDir -ProjectPath $workArea -Label ("seed.assignment[" + $definition.Index + "].work_area")
            )
        }

        $validation = $definition.Validation
        if ([string]::IsNullOrWhiteSpace($validation)) {
            $validation = Get-OwnerValidationCommand -RootDir $rootDir -Owner $definition.Owner
        }
        if ([string]::IsNullOrWhiteSpace($validation)) {
            throw "seed assignment block $($definition.Index) has no validation command for owner $($definition.Owner)"
        }

        if ([string]::IsNullOrWhiteSpace($definition.Task)) {
            throw "seed assignment block $($definition.Index) has no Task section"
        }

        if ($Resume) {
            $recoveredAssignments = @(Restore-StaleInProgressAssignments -RootDir $rootDir -Owner $definition.Owner -StaleAfterSeconds $StaleAfterSeconds)
            foreach ($recoveredAssignment in $recoveredAssignments) {
                Write-Output "recovered stale assignment for resume: $recoveredAssignment"
            }
        }

        $queueLease = Enter-AssignmentQueue $rootDir $definition.Owner
        Release-HarnessLock $queueLease
        $taskKey = ($definition.Owner + "|" + $definition.Title.Trim()).ToLowerInvariant()
        $existingState = Get-ExistingSeedAssignmentState -PlanId $planId -TaskKey $taskKey
        if ($null -ne $existingState.Passed) {
            $passedContent = Get-Content -LiteralPath $existingState.Passed.FullName
            $passedAssignmentId = Get-MarkdownValue -Content $passedContent -Key "assignment_id"
            if ([string]::IsNullOrWhiteSpace($passedAssignmentId)) {
                $passedAssignmentId = ($existingState.Passed.BaseName -replace "__pass$", "")
            }
            if (Test-AssignmentWorkerUnsettled $rootDir $passedAssignmentId) { throw 'unresolved worker prevents accepting previous pass' }
            $passedFeatureBranch = Get-MarkdownValue -Content $passedContent -Key "feature_branch"
            if ([string]::IsNullOrWhiteSpace($passedFeatureBranch)) {
                $passedFeatureBranch = Get-GitExpectedAssignmentBranch -RootDir $rootDir -Owner $definition.Owner -AssignmentId $passedAssignmentId
            }
            $relativeDonePath = Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $existingState.Passed.FullName
            $resultRows.Add([pscustomobject]@{
                Index = $definition.Index
                Owner = $definition.Owner
                Title = $definition.Title
                AssignmentId = $passedAssignmentId
                Action = "already_passed"
                Status = "skipped"
                Attempts = [int](Get-MarkdownValue -Content $passedContent -Key "retry_attempt")
                Result = "pass"
                Assignment = $relativeDonePath
                Packet = "none"
            }) | Out-Null
            if ($InvokeCodex -and -not $DryRun -and -not $PreflightOnly -and -not $SkipAutoAdvanceGit -and -not (Test-SeedAssignmentPromoted -FeatureBranch $passedFeatureBranch)) {
                $gitAdvanceStatus = "promoting"
                Invoke-SeedAssignmentPromotion -Owner $definition.Owner -AssignmentId $passedAssignmentId -FeatureBranch $passedFeatureBranch
            }
            continue
        }

        if ($null -ne $existingState.Failed) {
            $failedContent = Get-Content -LiteralPath $existingState.Failed.FullName
            $failedAssignmentId = Get-MarkdownValue -Content $failedContent -Key "assignment_id"
            if ([string]::IsNullOrWhiteSpace($failedAssignmentId)) {
                $failedAssignmentId = ($existingState.Failed.BaseName -replace "__fail$", "")
            }
            $failedRelativePath = Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $existingState.Failed.FullName
            $failedPacket = Join-Path $dispatchPackets ($failedAssignmentId + ".md")
            $failedRelativePacket = if (Test-Path -LiteralPath $failedPacket) {
                Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $failedPacket
            } else {
                "none"
            }

            if (-not $Resume) {
                $overallStatus = "fail"
                if ([string]::IsNullOrWhiteSpace($failureMessage)) {
                    $failureMessage = "previous failed assignment requires resume: $failedAssignmentId"
                }
                $resultRows.Add([pscustomobject]@{
                    Index = $definition.Index
                    Owner = $definition.Owner
                    Title = $definition.Title
                    AssignmentId = $failedAssignmentId
                    Action = "previous_failed_resume_required"
                    Status = "fail"
                    Attempts = [int](Get-MarkdownValue -Content $failedContent -Key "retry_attempt")
                    Result = "fail"
                    Assignment = $failedRelativePath
                    Packet = $failedRelativePacket
                }) | Out-Null
                if ($StopOnWorkerFailure) {
                    throw $failureMessage
                }
                continue
            }

            $retryAttemptRaw = Get-MarkdownValue -Content $failedContent -Key "retry_attempt"
            $nextRetryAttempt = 1
            if (-not [string]::IsNullOrWhiteSpace($retryAttemptRaw)) {
                [int]$parsedRetryAttempt = 0
                if ([int]::TryParse($retryAttemptRaw, [ref]$parsedRetryAttempt)) {
                    $nextRetryAttempt = $parsedRetryAttempt + 1
                }
            }
            $failureContext = Get-AssignmentFailureContext -AssignmentId $failedAssignmentId -FallbackFile $existingState.Failed.FullName
            $requeuedPath = Requeue-FailedAssignment -Owner $definition.Owner -AssignmentId $failedAssignmentId -NextAttempt $nextRetryAttempt -FailureContext $failureContext
            Write-Output "requeued failed assignment for resume: $requeuedPath"
            $existingState = Get-ExistingSeedAssignmentState -PlanId $planId -TaskKey $taskKey
        }

        $assignmentId = ""
        $assignmentFile = $null
        $packetFile = $null
        $featureBranch = ""
        $action = "created"

        if ($null -ne $existingState.Pending) {
            $existingContent = Get-Content -LiteralPath $existingState.Pending.FullName
            $assignmentId = Get-MarkdownValue -Content $existingContent -Key "assignment_id"
            if ([string]::IsNullOrWhiteSpace($assignmentId)) {
                $assignmentId = $existingState.Pending.BaseName
            }
            $featureBranch = Get-MarkdownValue -Content $existingContent -Key "feature_branch"
            if ([string]::IsNullOrWhiteSpace($featureBranch)) {
                $featureBranch = Get-GitExpectedAssignmentBranch -RootDir $rootDir -Owner $definition.Owner -AssignmentId $assignmentId
            }
            $assignmentFile = $existingState.Pending.FullName
            $candidatePacket = Join-Path $dispatchPackets ($assignmentId + ".md")
            if (Test-Path -LiteralPath $candidatePacket) {
                $packetFile = $candidatePacket
            }
            $action = "reused"

            if ($InvokeCodex -and -not ($DryRun -or $PreflightOnly) -and (Split-Path -Leaf $existingState.Pending.DirectoryName) -eq "in_progress") {
                $invokeLockPath = Get-AssignmentInvokeLockPath -RootDir $rootDir -AssignmentId $assignmentId
                if (Test-HarnessLockActive -LockPath $invokeLockPath -MaxAgeSeconds $StaleAfterSeconds) {
                    $overallStatus = "fail"
                    if ([string]::IsNullOrWhiteSpace($failureMessage)) {
                        $failureMessage = "assignment is already running with an active invoke lock: $assignmentId"
                    }
                    $relativeRunningAssignment = Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $assignmentFile
                    $relativeRunningPacket = if ($null -ne $packetFile -and (Test-Path -LiteralPath $packetFile)) {
                        Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $packetFile
                    } else {
                        "none"
                    }
                    $resultRows.Add([pscustomobject]@{
                        Index = $definition.Index
                        Owner = $definition.Owner
                        Title = $definition.Title
                        AssignmentId = $assignmentId
                        Action = "already_running"
                        Status = "running"
                        Attempts = 0
                        Result = "running"
                        Assignment = $relativeRunningAssignment
                        Packet = $relativeRunningPacket
                    }) | Out-Null
                    if ($StopOnWorkerFailure) {
                        throw $failureMessage
                    }
                    continue
                }
            }
        } else {
            $ownerDirs = Get-AssignmentDirectories -RootDir $rootDir -Owner $definition.Owner
            $titleToken = Get-GitSafeBranchToken -Value $definition.Title
            $assignmentId = ("{0}__{1:d2}__{2}" -f $planId, $definition.Index, $titleToken)
            $assignmentFile = Join-Path $ownerDirs.Inbox ($assignmentId + ".md")
            $packetFile = Join-Path $dispatchPackets ($assignmentId + ".md")
            $featureBranch = Get-GitExpectedAssignmentBranch -RootDir $rootDir -Owner $definition.Owner -AssignmentId $assignmentId
            $taskText = $definition.Task.Trim()
            $acceptanceText = $definition.Acceptance.Trim()
            if ([string]::IsNullOrWhiteSpace($acceptanceText)) {
                $acceptanceText = "- none"
            }
            $notesText = $definition.Notes.Trim()
            if ([string]::IsNullOrWhiteSpace($notesText)) {
                $notesText = "none"
            }
            $readFirstList = (($handoffContext.Read | ForEach-Object { "- $_" }) -join [Environment]::NewLine)
            $invokeCommand = (Convert-HarnessLayoutText $rootDir "pwsh -NoProfile -File harness/scripts/invoke_assignment_codex.ps1 -Agent $($definition.Owner) -AssignmentId $assignmentId")
            $relativeAssignmentFile = Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $assignmentFile
            $relativePacketFile = Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $packetFile

            $assignmentBody = @"
# Assignment

## Meta

- assignment_id: $assignmentId
- source_plan: $relativePlanPath
- source_plan_id: $planId
- seed_task_key: $taskKey
- seed_index: $($definition.Index)
- owner: $($definition.Owner)
- status: inbox
- feature_branch: $featureBranch
- validation: $validation
- result: pending
- retry_attempt: 0

## Scope

- title: $($definition.Title)
- work_area: $workArea
- dispatch_mode: $dispatchMode

## Task

$taskText

## Acceptance

$acceptanceText

## Notes

$notesText

## Handoff Packet

- read: $($handoffContext.Read -join ", ")
"@
            Write-Utf8File -Path $assignmentFile -Content $assignmentBody
            if (-not (Test-Path -LiteralPath $assignmentFile)) {
                throw "failed to create seed assignment file: $assignmentFile"
            }
            Write-Output "created seed assignment: $assignmentFile"

            $packetBody = @"
# Dispatch Packet

## Target

- owner: $($definition.Owner)
- assignment_id: $assignmentId
- title: $($definition.Title)
- work_area: $workArea
- feature_branch: $featureBranch
- assignment_file: $relativeAssignmentFile
- source_plan: $relativePlanPath

## Read First

$readFirstList

## Task

$taskText

## Acceptance

$acceptanceText

## Validation

- validation: $validation

## Git Context

- feature_branch: $featureBranch
- rule: live execution must happen on the assignment feature branch, not on main, dev, or test branches
- worktree_mode: each live assignment runs in its own isolated git worktree under harness/state/worktrees
- serial_dispatch_note: seed handoff currently dispatches one assignment at a time even though worker execution is isolated

## Send This To The Subagent

Read the listed docs first. Then claim assignment $assignmentId, work only in $workArea unless interface updates are required, validate with $validation, and complete assignment $assignmentId with the correct result.

## Live Codex Invocation

- command: $invokeCommand
- note: run this from the repository root to hand the assignment to a live Codex worker; the runner will create or reuse an isolated worktree for $featureBranch
"@
            Write-Utf8File -Path $packetFile -Content $packetBody
            if (-not (Test-Path -LiteralPath $packetFile)) {
                throw "failed to create seed dispatch packet: $packetFile"
            }
            Write-Output "created seed packet: $packetFile"

            $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            $entry = @"
- time: $timestamp
  - source: seed_plan
  - plan: $relativePlanPath
  - plan_id: $planId
  - owner: $($definition.Owner)
  - title: $($definition.Title)
  - action: created
  - assignment_id: $assignmentId
  - assignment: $relativeAssignmentFile
  - packet: $relativePacketFile
"@
            Append-DispatchLogEntries -Entry $entry
        }

        $workerAttempts = 0
        $assignmentResult = if ($InvokeCodex -and -not ($DryRun -or $PreflightOnly)) { "pending" } else { "not-run" }
        if ($InvokeCodex) {
            $workerOutcome = Invoke-AssignmentWorkerWithRetry -Owner $definition.Owner -AssignmentId $assignmentId
            $workerAttempts = $workerOutcome.Attempts
            $assignmentResult = $workerOutcome.Result
            if ($workerOutcome.Success) {
                if ($action -eq "reused") {
                    $action = "reused_and_invoked"
                } else {
                    $action = "created_and_invoked"
                }
                if (-not $DryRun -and -not $PreflightOnly -and -not $SkipAutoAdvanceGit) {
                    # A failed promotion stops the plan: later assignments would start
                    # from a dev that lacks this work.
                    $gitAdvanceStatus = "promoting"
                    try {
                        Invoke-SeedAssignmentPromotion -Owner $definition.Owner -AssignmentId $assignmentId -FeatureBranch $featureBranch
                    } catch {
                        $gitAdvanceStatus = "fail"
                        $gitAdvanceFailure = $_.Exception.Message
                        throw ("promotion into dev failed for " + $assignmentId + ": " + $gitAdvanceFailure)
                    }
                }
            } else {
                if ($action -eq "reused") {
                    $action = "reused_and_failed"
                } else {
                    $action = "created_and_failed"
                }
                $overallStatus = "fail"
                if ($workerOutcome.StopKind -ne "none") {
                    # The plan stops here and keeps the assignment and its worktree for the operator.
                    $stopKind = $workerOutcome.StopKind
                    $stopReason = $workerOutcome.StopReason
                    $stopAssignmentId = $assignmentId
                    $action = "stopped_" + $stopKind
                    if ([string]::IsNullOrWhiteSpace($failureMessage)) {
                        $failureMessage = "stopped ($stopKind) at ${assignmentId}: $stopReason"
                    }
                } elseif ([string]::IsNullOrWhiteSpace($failureMessage)) {
                    $failureMessage = "assignment failed after $workerAttempts attempt(s): $assignmentId"
                    if (-not [string]::IsNullOrWhiteSpace($workerOutcome.Error)) {
                        $failureMessage += "`n" + $workerOutcome.Error
                    }
                }
                if ($StopOnWorkerFailure) {
                    throw $failureMessage
                }
            }
        }

        $currentState = Get-AssignmentLifecycleRecord -Owner $definition.Owner -AssignmentId $assignmentId
        $assignmentPathForSummary = $assignmentFile
        if ($currentState.State -ne "missing" -and -not [string]::IsNullOrWhiteSpace($currentState.File)) {
            $assignmentPathForSummary = $currentState.File
        }
        $relativeAssignmentPath = Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $assignmentPathForSummary
        $relativePacketPath = if ($null -ne $packetFile -and (Test-Path -LiteralPath $packetFile)) {
            Get-RelativeProjectPath -RootDir $rootDir -AbsolutePath $packetFile
        } else {
            "none"
        }
        $resultRows.Add([pscustomobject]@{
            Index = $definition.Index
            Owner = $definition.Owner
            Title = $definition.Title
            AssignmentId = $assignmentId
            Action = $action
            Status = $(if ($assignmentResult -eq "fail") { "fail" } else { "ok" })
            Attempts = $workerAttempts
            Result = $assignmentResult
            Assignment = $relativeAssignmentPath
            Packet = $relativePacketPath
        }) | Out-Null
        if ($stopKind -ne "none") {
            break
        }
    }

    if ($InvokeCodex -and -not $DryRun -and -not $PreflightOnly -and -not $SkipAutoAdvanceGit -and $overallStatus -eq "pass") {
        try {
            # Each passing assignment was already promoted into dev as it finished.
            $approvalCandidate = Prepare-MainApprovalCandidate -PlanId $planId
            $gitAdvanceStatus = "approval_requested"
        } catch {
            $gitAdvanceStatus = "fail"
            $gitAdvanceFailure = $_.Exception.Message
            $overallStatus = "fail"
            if ([string]::IsNullOrWhiteSpace($failureMessage)) {
                $failureMessage = $gitAdvanceFailure
            }
        }
    } elseif ($InvokeCodex -and -not $DryRun -and -not $PreflightOnly -and $SkipAutoAdvanceGit) {
        $gitAdvanceStatus = "skipped"
    }
} catch {
    $overallStatus = "fail"
    $failureMessage = $_.Exception.Message
} finally {
    $resultLines = @()
    foreach ($row in $resultRows) {
        $resultLines += @(
            "- index: $($row.Index)"
            "  - owner: $($row.Owner)"
            "  - title: $($row.Title)"
            "  - assignment_id: $($row.AssignmentId)"
            "  - action: $($row.Action)"
            "  - status: $($row.Status)"
            "  - result: $($row.Result)"
            "  - attempts: $($row.Attempts)"
            "  - assignment: $($row.Assignment)"
            "  - packet: $($row.Packet)"
        ) -join [Environment]::NewLine
    }
    if ($resultLines.Count -eq 0) {
        $resultLines = @("- none")
    }

    $summary = @"
# Seed Dispatch Summary

## Meta

- plan_file: $relativePlanPath
- plan_id: $planId
- dispatch_mode: $dispatchMode
- invoke_mode: $invokeMode
- resume: $(if ($Resume) { "true" } else { "false" })
- max_worker_attempts: $MaxWorkerAttempts
- stale_after_seconds: $StaleAfterSeconds
- stop_on_worker_failure: $(if ($StopOnWorkerFailure) { "true" } else { "false" })
- auto_advance_git: $(if ($SkipAutoAdvanceGit) { "false" } else { "true" })
- status: $overallStatus
- recorded_at: $((Get-Date).ToString("o"))

## Plan

- summary: $(if ([string]::IsNullOrWhiteSpace($planSummary)) { "none" } else { $planSummary })
- assignment_count: $(@($assignmentBlocks).Count)

## Failure

- message: $(if ([string]::IsNullOrWhiteSpace($failureMessage)) { "none" } else { $failureMessage })

## Stop

- kind: $stopKind
- assignment_id: $(if ([string]::IsNullOrWhiteSpace($stopAssignmentId)) { "none" } else { $stopAssignmentId })
- reason: $(if ([string]::IsNullOrWhiteSpace($stopReason)) { "none" } else { $stopReason })

## Git Advance

- status: $gitAdvanceStatus
- failure: $(if ([string]::IsNullOrWhiteSpace($gitAdvanceFailure)) { "none" } else { $gitAdvanceFailure })
- test_branch: $(if ($null -eq $approvalCandidate) { "none" } else { $approvalCandidate.TestBranch })
- approval_id: $(if ($null -eq $approvalCandidate -or [string]::IsNullOrWhiteSpace($approvalCandidate.ApprovalId)) { "none" } else { $approvalCandidate.ApprovalId })
- test_worktree: $(if ($null -eq $approvalCandidate) { "none" } else { $approvalCandidate.TestWorktreePath })

## Dev Promotions

$(if ($promotionQueue.Count -eq 0) { "- none" } else { ($promotionQueue | ForEach-Object { "- $($_.AssignmentId) ($($_.FeatureBranch)): promoted; cleanup: $($_.Cleanup)" }) -join [Environment]::NewLine })

## Results

$($resultLines -join [Environment]::NewLine)
"@
    Write-Utf8File -Path $summaryFile -Content $summary
    Release-HarnessLock -LockPath $dispatchLock
    if ($InvokeCodex -and -not $DryRun -and -not $PreflightOnly) {
        # Every live run ends with a notification: a classified stop, completion, or an
        # unexpected error that ended the run without a stop kind (F-25).
        # A notification problem is reported but never changes the run result.
        try {
            $projectName = (Get-ProjectProfile -RootDir $rootDir).project.name
            $notifyEvent = if ($stopKind -eq "budget") { "budget" } elseif ($stopKind -ne "none" -or $overallStatus -ne "pass") { "stop" } else { "completion" }
            $kind = if ($stopKind -ne "none") { $stopKind } elseif ($overallStatus -ne "pass") { "error" } else { "completion" }
            $reasonText = if ($kind -eq "error") { $failureMessage } else { $stopReason }
            $text = Format-HarnessStopNotification $projectName $kind $(if ($stopAssignmentId) { $stopAssignmentId } else { "none" }) $reasonText $relativePlanPath
            foreach ($sent in @(Send-HarnessNotification $rootDir $notifyEvent $text)) { Write-Output ("notification: {0} {1}{2}" -f $sent.channel, $sent.status, $(if ($sent.status -ne 'sent' -and $sent.detail) { " (" + $sent.detail + ")" } else { "" })) }
        } catch {
            Write-Output ("warning: notification failed: " + (Protect-HarnessNotificationText $_.Exception.Message))
        }
    }
}

Write-Output "plan: $planPath"
Write-Output "plan_id: $planId"
Write-Output "dispatch_mode: $dispatchMode"
Write-Output "summary: $summaryFile"
Write-Output "status: $overallStatus"
if ($null -ne $approvalCandidate) {
    Write-Output "test_branch: $($approvalCandidate.TestBranch)"
    Write-Output "approval_id: $($approvalCandidate.ApprovalId)"
}
if (-not [string]::IsNullOrWhiteSpace($failureMessage)) {
    Write-Output "failure: $failureMessage"
}
if ($stopKind -ne "none") {
    Write-Output "stop: $stopKind"
    Write-Output "stop_reason: $stopReason"
}

$statusScript = Join-Path $PSScriptRoot "get_harness_status.ps1"
if (Test-Path -LiteralPath $statusScript) {
    Invoke-HarnessPowerShellFile -FilePath $statusScript -Arguments @("-Quiet") -AllowFailure | Out-Null
}

if ($overallStatus -ne "pass") {
    throw $failureMessage
}
