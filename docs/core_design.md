# Harness 핵심 설계서 (초안)

- 상태: **초안 v0.1 (2026-12-03)** — 사용자 검토 전. 코드 변경 없음.
- 목적: 흩어진 기능을 "핵심 엔진"과 "주변 기능"으로 나누고, 이후 리팩터링·재작성의 기준선으로 씁니다.
- 범위: 이 문서는 **무엇을 왜** 만드는지 고정합니다. 개별 옵션·명령 사용법은 기존 문서([cli.md](cli.md), [user_actions_and_commands.md](user_actions_and_commands.md))가 기준입니다.
- 부록 A에 핵심 흐름만 담은 **최소 버전(MVP)** 설계가 있습니다.

---

## 1. 한 문장 정의

> Harness는 AI 코딩 worker에게 작업을 배정하고, **worker의 말이 아니라 실행 증거로** 성공을 판정하고, 실패하면 정해진 한도 안에서 재시도하며, 검증된 결과만 사람이 승인한 범위에서 Git으로 승격시키는 **통제 루프**입니다.

이 정의에 들어가지 않는 기능은 모두 주변 기능(6절)입니다.

## 2. 핵심 흐름

```
 plan.md ──► [1 배정] ──► [2 실행] ──► [3 검증] ──┬─ pass ──► [5 승격 gate] ──► (사람 승인) ──► merge
                ▲                                 │
                └──────── [4 재시도] ◄── fail ────┘  (한도 초과 시 중단·보고)
```

| 단계 | 입력 | 출력 | 실패 시 |
| --- | --- | --- | --- |
| 1 배정 | 계획의 작업 1개, owner | `Assignment` (queued → claimed) | 중복 활성 작업이면 거부 |
| 2 실행 | Assignment, provider 설정, 예산 | `Invocation` 기록 + provider 결과 + 사용량 | provider 실패 이벤트·timeout·비정상 exit → 실패 |
| 3 검증 | Assignment의 `validation` 명령, worker 종료 상태 | `Evidence` (exit code, HEAD, 소스 hash, 로그 hash) | 명령 실패·코드 변경·증거 불일치 → 실패 |
| 4 재시도 | 실패 Evidence/로그, 시도 횟수 | 새 Assignment(재시도 프롬프트 포함) | 한도 초과·미해결 worker → 중단 |
| 5 승격 | pass Evidence, gate 결과, 승인 기록 | feature → dev(integration) → main 후보 | 승인 범위 불일치 → 거부 |

**핵심은 3단계입니다.** 나머지 단계는 3단계의 판정을 믿을 수 있게 만들거나(2: 누가 언제 무엇을 실행했는지 기록), 그 판정을 소비합니다(4, 5).

## 3. 핵심 개념 (데이터 모델)

모든 상태는 저장소 안 `state/`(이식 배치는 `harness/state/`)의 JSON 파일이며 원자적으로 씁니다.

| 개념 | 정체 | 핵심 필드 | 현재 위치 |
| --- | --- | --- | --- |
| **Assignment** | 작업 1건 | id, owner, prompt, `validation`, status, result, attempt | `assignments/<owner>/{inbox,in_progress,done}/*.md` |
| **Invocation** | worker 실행 1회 | invocation_id, assignment_id, provider 계약, 상태(starting/running/exited/settled), exit_code, timed_out | `state/locks/invoke_<id>/worker.json` |
| **ProviderResult** | provider 출력의 정규화 | execution_status, response_status, error_kind, usage | Invocation·Usage에 포함 |
| **UsageReservation** | 실행 전 예산 예약 | invocation_id, provider, model, usage(known/unknown) | `state/usage/<invocation>.json` |
| **Evidence** | 검증 실행 1회의 증거 | command, exit_code, HEAD, index tree, 소스 SHA-256, 로그 SHA-256, assignment hash, invocation_id | `state/validation/<guid>.json` |
| **Lease** | 잠금 | 이름, 소유자 run id, OS 파일 핸들 | `state/locks/*` |
| **Journal** | 큐 전환 트랜잭션 | source/target, 전후 hash, pending/committed | `assignments/<owner>/.transitions/` |
| **Approval** | 사람의 승격 승인 | repo root, source branch/head, target, stage, 결정 | Git workflow 상태 파일의 `approvals`·`promotions` 목록 (`git_workflow_common.ps1`) |

### 3.1 상태 기계

**Assignment**

```
queued ──claim──► in_progress ──complete(pass, 유효 Evidence)──► done/pass
                      │
                      ├──complete(fail)──────────────────────► done/fail ──► (재시도: 새 Assignment)
                      └──Invocation 미해결──────────────────► needs_recovery (자동 진행 금지)
```

**Invocation**

```
(없음) ─► starting ─► running ─► exited ─► settled
            │           │
            └───────────┴── 부모·host 비정상 종료 시 그대로 남음 → 재실행 차단, 사람 확인 필요
```

## 4. 불변 규칙

엔진의 정체성입니다. 리팩터링·재작성 후에도 **모두** 테스트로 보장되어야 합니다.

| ID | 규칙 | 지키는 곳(현재) |
| --- | --- | --- |
| I1 | 성공은 Evidence(코드·HEAD·로그·worker 종료) 바인딩으로만 판정. `result: pass` 문자열·AI 설명 불신 | `assignment_evidence.ps1`, `complete_assignment.ps1` |
| I2 | Provider의 명시적 실패 이벤트는 exit 0이어도 실패. 미지원 provider로 대체 실행 금지 | `provider_contract.ps1`, `provider_*.ps1` |
| I3 | 사용량을 모르면 null/unknown이지 0이 아님. 불확실한 예약을 자동 삭제·환불하지 않음 | `execution_usage.ps1` |
| I4 | 불확실한 worker(starting/running)는 자동 재실행·해제하지 않음 (fail closed) | `assignment_state.ps1`, `run_assignment_worker.ps1` |
| I5 | 잠금은 lease 객체로만. 경과 시간만으로 활성 소유자 무시 금지 | `harness_common.ps1` (lease 함수들) |
| I6 | 큐 전환은 journal을 거쳐 원자적·멱등 복구 가능 | `assignment_state.ps1` |
| I7 | 승인은 repo root·source branch/head·target·stage에 묶임. 범위 다른 승인 재사용 금지 | `git_workflow_common.ps1`, `authorize_branch_promotion.ps1` |
| I8 | 권한을 넓혀 통과시키지 않음 (bypassPermissions·무제한 shell·sandbox 우회 금지) | `provider_*.ps1` 인수 구성 |
| I9 | 로그·증거는 쓰기 전 비밀값 마스킹 | `secret_redaction.ps1` |
| I10 | 실행 1회 시간 상한 초과 시 provider 트리만 종료, 결과는 실패·usage unknown | `worker_timeout_watchdog.ps1` |

## 5. 핵심 모듈 경계 (목표 구조)

의존 방향은 위에서 아래로만 흐릅니다. 아래 계층은 위 계층을 모릅니다.

```
┌─────────────────────────────────────────────────────────────┐
│ 진입점      cli (harness.ps1)                               │
├─────────────────────────────────────────────────────────────┤
│ 오케스트레이션  loop: plan 파싱 → 배정 → 실행 → 검증 → 재시도 │
│               promote: gate 실행 → 승인 확인 → merge        │
├─────────────────────────────────────────────────────────────┤
│ 도메인   queue(Assignment+Journal)  worker(Invocation+host)  │
│          evidence(검증 실행·판정)   budget(Usage 예약·한도)  │
│          approval(승인 기록·범위 대조)                        │
├─────────────────────────────────────────────────────────────┤
│ 어댑터   provider/{contract,codex,claude}   git(읽기·merge)  │
├─────────────────────────────────────────────────────────────┤
│ 기반     store(원자적 JSON·UTF-8)  lease  layout(경로)  redact│
└─────────────────────────────────────────────────────────────┘
```

| 목표 모듈 | 책임 | 하지 않는 것 |
| --- | --- | --- |
| `store` | 원자적 파일 쓰기, UTF-8, JSON 읽기/쓰기 | 비즈니스 판단 |
| `lease` | acquire/release, 소유자 확인 | 시간 기반 강제 해제 |
| `layout` | 독립/이식 배치에 따른 경로 계산 | 파일 생성 |
| `redact` | 비밀값 마스킹 | 로그 저장 |
| `provider/*` | 실행 인수 구성, 출력 → ProviderResult 정규화 | 예산·큐·성공 판정 |
| `git` | HEAD·branch·tree·hash 조회, 승인된 merge 실행 | 정책 판단 |
| `queue` | Assignment 상태 전환(journal), 복구 | worker 실행 |
| `worker` | Invocation 기록, host 프로세스, timeout | 성공 판정 |
| `evidence` | validation 명령 실행, Evidence 생성·재검사 | 재시도 결정 |
| `budget` | 실행 전 예약, 한도 검사, 결과 기록 | 실행 |
| `approval` | 승인 요청·결정 기록, 범위 대조 | merge 실행 |
| `loop` | seed 계획 순차 실행, 재시도 한도, 재개 | Git 정책 세부 |
| `promote` | gate 실행 → approval 확인 → git merge | 검증 명령 정의 |

## 6. 주변 기능 (핵심 밖)

핵심 루프가 없어도 존재 이유가 있거나, 핵심 루프를 **편하게** 해 줄 뿐인 기능입니다. 리팩터링 중에는 손대지 않고, 핵심을 정리한 뒤 하나씩 "유지 / 별도 패키지로 분리 / 제거"를 결정합니다.

| 묶음 | 현재 스크립트 | 1차 의견 |
| --- | --- | --- |
| 프로젝트 초기화·intake | `init_project_adapter`, `start_from_intake`, `review_project_intake`, `generate_env_manifest`, `generate_profile_docs`, `intake_safety` | 유지하되 `harness init`으로 축소. 언어 프리셋은 데이터 파일로 |
| 현황판 | `get_harness_dashboard`, `start_harness_dashboard`, `harness_dashboard_server.py`, `dashboard/` | 유지 (읽기 전용, 핵심 상태 파일만 소비) |
| 알림 | `send_harness_notification` | 선택 기능 |
| GitHub 서버 정책·PR | `install_github_ruleset`, `audit_github_policy`, `open_pr_candidate`, `check_pr_status`, `merge_pr_if_allowed`, `github_*_common` | `promote`의 선택적 원격 백엔드로 분리 |
| 플랫폼 엔지니어링 생성기 | `install_dev_environment`, `install_service_contract`, `install_github_actions_workflow`, `install_precommit_baseline`, `install_security_baseline`, `install_release_provenance_workflow` 및 각 `audit_*`, `platform_engineering_common`, `security_quality_common` | **제거 또는 별도 저장소 후보.** Harness 정의(1절)와 무관 |
| 검증 사이클 shell 진입점 | `run_build/unit/integration/benchmark_smoke.sh`, `run_harness_cycle.*` | `evidence`의 validation 명령으로 통합 검토 |
| 이식 런타임 | `setup_portable_runtime.sh`, `resolve_powershell.sh`, `path_common.sh`, `powershell_env.sh`, `invoke_harness.sh`, `run_harness_shell.ps1` | 유지 (layout·진입점) |
| 자체 gate·hook | `run_self_gate`, `install_git_hooks`, `assert_git_action_allowed`, `githooks/`, `bootstrap_initial_commit` | 유지, `promote`와 정책 공유 |

## 7. 현재 코드 → 목표 모듈 매핑

| 현재 파일 (줄 수) | 목표 | 작업 |
| --- | --- | --- |
| `harness_common.ps1` (1,222, 함수 47개) | `store`·`lease`·`layout`·프로필 로딩으로 **분할** | 가장 먼저. 함수별 호출자 조사 후 이동 |
| `git_workflow_common.ps1` (1,516, 함수 54개) | `git`(조회)·`approval`·`promote`·hook 정책으로 **분할** | 두 번째 |
| `dispatch_seed_plan.ps1` (1,260) | `loop`로 축소. 계획 파싱·재시도·재개·승격 호출을 함수 단위로 분리 | 세 번째 |
| `invoke_assignment_codex.ps1` (372) | `worker` 진입점. 이름을 provider 중립으로 (`invoke_assignment.ps1`) | 기존 이름은 얇은 호환 wrapper로 유지 |
| `assignment_state.ps1`, `claim_/complete_assignment.ps1`, `repair_assignment_state.ps1` | `queue` | 정리만 |
| `assignment_evidence.ps1`, `validation_command.ps1` | `evidence` | 정리만 |
| `execution_usage.ps1`, `get_execution_usage.ps1` | `budget` | 정리만 |
| `run_assignment_worker.ps1`, `worker_timeout_watchdog.ps1` | `worker` | 정리만 |
| `provider_*.ps1` | `provider/*` | 유지 |
| `generate_retry_prompt.ps1`, `dispatch_retry_prompt.ps1`, `run_retry_handoff.ps1` | `loop`의 재시도 부분 | 통합 검토 |
| `harness.ps1`, `harness_cli.ps1` | 진입점 | 유지 |

## 8. 리팩터링 진행 원칙과 순서

**원칙**

1. 기존 회귀(현재 290건)가 정답지입니다. 각 단계 끝에서 PS5.1·PS7 모두 전부 통과해야 다음 단계로 갑니다.
2. 동작 변경과 구조 변경을 한 커밋에 섞지 않습니다.
3. 공개 진입점(스크립트 이름·인수·종료 코드)은 바꾸지 않거나 호환 wrapper를 남깁니다.
4. 4절 불변 규칙마다 최소 1개의 이름 붙은 테스트가 있는지 먼저 표로 확인합니다(없으면 테스트부터 추가).

**순서**

| 단계 | 내용 | 완료 기준 |
| --- | --- | --- |
| R0 | 불변 규칙 ↔ 테스트 대응표 작성, 빠진 테스트 추가 | I1~I10 모두 테스트 이름 연결 |
| R1 | 실제 대상 저장소 1개로 유료 사이클 1회 (사용자 승인) | 실패 지점 목록 확보 |
| R2 | `harness_common` 분할 (`store`/`lease`/`layout`/profile) | 회귀 전부 통과, 파일당 400줄 이하 |
| R3 | `git_workflow_common` 분할 | 같음 |
| R4 | `dispatch_seed_plan` → `loop` 축소, 재시도 스크립트 통합 | 같음 |
| R5 | 주변 기능 처분 결정·실행 (6절 표) | 사용자 결정 반영, 문서·inventory 갱신 |
| R6 | 압축 스타일 → 읽기 쉬운 형식 (파일 단위 별도 커밋) | 동작 변경 없음 |

## 9. 사용자 결정이 필요한 것

1. 6절 "플랫폼 엔지니어링 생성기" 묶음을 제거할지, 별도 저장소로 뺄지, 유지할지.
2. R1(실제 유료 사이클)을 리팩터링 전에 할지 후에 할지. 권장은 **전**입니다. 실제로 깨지는 곳을 먼저 알아야 구조를 맞게 나눌 수 있습니다.
3. 부록 A의 최소 버전을 만들지, 만든다면 어떤 언어와 어느 저장소에 둘지.
4. 보류 과제 13~16(작업 schema/DAG 등)은 이 설계에서도 계속 범위 밖으로 둘지.

---

## 부록 A. 최소 버전(MVP) 설계

목표: **1절 정의를 만족하는 가장 작은 구현.** 읽는 사람이 30분 안에 전체 흐름을 이해할 수 있어야 합니다. 포트폴리오 데모와 "새 구조의 참조 구현" 역할을 겸합니다.

### A.1 들어가는 것 / 빠지는 것

| 들어감 (핵심 루프) | 빠짐 (현재 엔진에만 있음) |
| --- | --- |
| Markdown 계획 → 작업 목록 | intake 질문·환경 manifest·언어 프리셋 |
| 작업당 git worktree 격리 | 다중 owner 큐·owner별 lease |
| provider 1개(fake) + 실제 1개(Claude 또는 Codex) 어댑터 | provider 2종 동시 지원 |
| Invocation 기록(starting/running/exited/settled) + 미해결 시 차단 | 분리된 worker host 프로세스 (MVP는 동기 실행) |
| validation 명령 실행 → Evidence(exit, HEAD, 소스 hash, 로그 hash) | 큐 전환 journal (MVP는 작업 상태 파일 1개를 원자적으로 교체) |
| 실패 시 로그 요약을 붙인 재시도 (최대 N회) | 실패 유형 분류기·담당자 재배정 |
| 실행 1회 timeout, 총 실행 횟수 한도, usage unknown 처리 | 토큰·시간 누적 예산, 동시 실행 |
| pass 작업 branch를 통합 branch로 merge하기 전 사람 확인(승인 파일, head에 묶임) | main PR·GitHub ruleset·hook·gate 3단계 |
| 비밀값 마스킹(패턴 몇 개) | 현황판, 알림, 플랫폼 생성기, 이식 shell 런타임 |

유지하는 불변 규칙: **I1, I2, I3, I4, I7(축소판), I8, I9, I10.** I5·I6은 단일 프로세스·단일 상태 파일이라 단순한 파일 잠금 1개로 대체합니다.

### A.2 구조

```
mini-harness/
  harness/
    cli.py          # run / status / approve / resume
    plan.py         # Markdown 계획 → [Task(id, prompt, validation)]
    store.py        # 원자적 JSON 쓰기, 실행 잠금 1개
    worktree.py     # git worktree 생성·HEAD·소스 hash
    provider.py     # Provider 프로토콜 + FakeProvider + ClaudeProvider(또는 Codex)
    runner.py       # Invocation 기록, timeout, ProviderResult 정규화
    evidence.py     # validation 실행 → Evidence, 재검사
    loop.py         # 배정 → 실행 → 검증 → 재시도 → 승인 대기
    promote.py      # 승인 확인(head 바인딩) → merge
    redact.py
  tests/            # FakeProvider로 전 흐름 + 불변 규칙별 테스트
  examples/plan.md
```

예상 규모: 본체 700~1,000줄, 테스트 500~800줄.

### A.3 상태 파일 (작업당 1개)

```json
{
  "task_id": "t1",
  "status": "verifying",
  "attempt": 2,
  "branch": "harness/t1",
  "invocations": [
    { "id": "…", "state": "settled", "exit_code": 0, "timed_out": false,
      "provider_result": { "execution_status": "succeeded", "error_kind": "none",
                           "usage": { "status": "unknown", "input_tokens": null, "output_tokens": null } } }
  ],
  "evidence": { "command": "pytest -q", "exit_code": 0, "head": "abc123",
                "source_sha256": "…", "log_sha256": "…", "invocation_id": "…" },
  "approval": null
}
```

`status`: `queued → running → verifying → passed | failed | needs_recovery → awaiting_approval → merged`

### A.4 핵심 루프 (의사 코드)

```
for task in plan:
    st = load_or_create(task)
    if st.has_unsettled_invocation(): mark needs_recovery; stop          # I4
    while st.attempt < MAX_ATTEMPTS:
        inv = runner.run(provider, prompt(task, last_failure), timeout)  # I2, I10
        if inv.failed: record; attempt++; continue
        ev = evidence.run(task.validation, worktree)                      # I1
        if ev.passed and evidence.still_valid(ev): st.status = awaiting_approval; break
        last_failure = redact(tail(ev.log)); attempt++                    # I9
    else: st.status = failed; stop

harness approve t1 --head <sha>       # 사람: 현재 head에 묶인 승인 기록   (I7)
harness promote t1                    # 승인 head == 현재 head 이고 evidence 유효할 때만 merge
```

### A.5 시연 시나리오 (fake provider)

1. `examples/plan.md`에 작업 2개. FakeProvider는 1번째 시도에서 테스트를 깨뜨리는 코드를, 2번째 시도에서 고친 코드를 씀.
2. `harness run examples/plan.md` → t1: 1차 실패 → 재시도 → 통과 → 승인 대기.
3. FakeProvider가 "pass" 파일만 쓰고 테스트는 깨진 경우 → **성공으로 인정되지 않음**(I1 시연).
4. FakeProvider가 exit 0이지만 실패 이벤트를 내는 경우 → 실패(I2 시연).
5. `harness approve` 후 branch에 커밋 추가 → `promote` 거부(I7 시연).

### A.6 언어·위치 선택지

| 선택 | 장점 | 단점 |
| --- | --- | --- |
| **Python 3.10+, 별도 저장소 (권장: 데모 목적일 때)** | 짧고 읽기 쉬움, 크로스 플랫폼, pytest | 현재 엔진과 코드 공유 없음. 두 구현 유지 부담 |
| PowerShell 7 전용, 이 저장소 `mini/` | 현재 엔진과 같은 언어, 나중에 엔진 코어로 승격 가능 | PS5.1 규칙과 충돌(별도 규칙 필요), 데모 가독성은 Python보다 낮음 |
| 만들지 않고 리팩터링만 진행 | 유지할 구현이 하나 | "한눈에 보이는 결과물"이 늦어짐 |
