#!/bin/bash

#########################################################################
# Run All Tests
#
# Master test runner that executes all test suites
#########################################################################

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

# Valid suite names (single source of truth for the argument parser)
SUITE_PATTERN="setup|env_loading|full_setup|idempotency|smoke|sync_dotfiles|tmux_config|zerotier|oref_alert_monitor|p0_fixes|p1_fixes|p2_followups|security_fixes|runner_wiring|dead_scripts_removed|monitor_switch|monitor_switch_restore|sync_encrypted_units|bisync_run|storagebox_status|merkle_snap|resync_loop|mount_check|recover_script|install_binaries|setup_bootstrap|sync_env_flow|sync_dotfiles_conflicts|shell_libs|setup_steps|update_infrastructure|security_tools|secrets_off_argv|whatsapp_backup|small_tools|secrets_health|recover_hdd_rebuild|sync_encrypted_prompts|storagebox_mount_health|sysboard|log_sentinel|captcha_solver|yad2_watch|fsrv|assi_sandbox|gpu_box|ops_scripts|lazy_bw_session|docker|all"

# Test tracking
TOTAL_SUITES=0
PASSED_SUITES=0
FAILED_SUITES=0

# Arrays to track results
declare -a SUITE_NAMES
declare -a SUITE_RESULTS
declare -a SUITE_OUTPUTS

# Help function
show_help() {
    echo "Usage: $0 [OPTIONS] [TEST_SUITE...]"
    echo ""
    echo "Run all or specific test suites for the env repository."
    echo ""
    echo "Options:"
    echo "  -h, --help              Show this help message"
    echo "  -q, --quiet             Suppress detailed output"
    echo "  --skip-docker           Skip Docker tests (requires Docker)"
    echo "  --only SUITE            Run only the specified test suite"
    echo ""
echo "Available Test Suites:"
echo "  setup                   Test setup script functionality"
echo "  env_loading             Test .env.zsh loading"
echo "  full_setup              Test full setup integration"
echo "  idempotency             Test idempotency"
echo "  smoke                   Smoke tests (post-setup verification)"
echo "  sync_dotfiles           Test sync_dotfiles.sh functionality"
echo "  tmux_config             Test tmux configuration validity"
echo "  zerotier                Test zerotier_clients function"
echo "  oref_alert_monitor      Test oref_alert_monitor.sh"
 echo "  p0_fixes                P0 bug fix regression tests"
 echo "  p1_fixes                P1 code-review fix regression tests"
 echo "  p2_followups            P2 code-review follow-up regression tests"
echo "  security_fixes          P0 security fix regression tests"
echo "  runner_wiring           Test runner wiring + stale-path fixes"
echo "  dead_scripts_removed    Verify abandoned scripts stay deleted"
echo "  monitor_switch          Test monitor-switch resolver (pytest)"
echo "  monitor_switch_restore  Test monitor-switch state + restore"
echo "  sync_encrypted_units    Test sync_encrypted hash/debris/age units"
echo "  bisync_run              Test StorageBox bisync runner (temp dirs, no network)"
echo "  storagebox_status       Test StorageBox status check (temp log, stub sender)"
echo "  merkle_snap             Test merkle shrink tripwire (temp tree, stub sender)"
echo "  resync_loop             Test StorageBox resync loop (stub runner)"
echo "  mount_check             Test mount-check UUID matching (stub findmnt/lsblk)"
echo "  recover_script          Static checks of recover-from-box.sh"
echo "  install_binaries         Test on-demand binary installer (local fixtures, no network)"
echo "  setup_bootstrap         Test setup.sh repo detection and first-run config (temp dirs)"
echo "  sync_env_flow           Test sync_env.sh commit consent and step isolation (temp git repos)"
echo "  sync_dotfiles_conflicts   Test sync_dotfiles.sh conflict handling and link cleanup (temp dirs)"
echo "  shell_libs              Test shell libraries under bash and zsh (temp dirs)"
echo "  setup_steps             Test setup.sh zsh/pipx/cron steps with stubbed system commands"
echo "  update_infrastructure   Test update_infrastructure.sh direction and apply (temp git repos)"
echo "  security_tools            Test letmein bind, cam_web CORS, camera discovery and error handling"
echo "  secrets_off_argv          Test tokens stay off curl arguments and mount-probe detection (stubs)"
echo "  whatsapp_backup           Test whatsapp-backup.sh with a stub rclone (temp dirs)"
echo "  small_tools                Test tool fixes with stubs (new_claude path, generate_image body, ignore rules)"
echo "  secrets_health            Test the secrets-backup staleness alert (stub sender)"
echo "  recover_hdd_rebuild        Test the disk-rebuild script's refusals with stubbed commands"
echo "  sync_encrypted_prompts   Test sync_encrypted.sh key prompts without a terminal (temp HOME)"
echo "  storagebox_mount_health  Test StorageBox rclone FUSE mounts respond"
echo "  sysboard               Test sysboard dashboard script"
echo "  log_sentinel           Unit tests for log_sentinel.py (hermetic)"
echo "  captcha_solver         Contract tests for captcha_solver.py"
echo "  yad2_watch             Unit tests for yad2_ra_watch parse_listing"
echo "  fsrv                   Integration tests for fleet file server"
echo "  assi_sandbox           Structural tests for assi-sandbox units"
echo "  gpu_box                bench_power_ab power-cap restore (fake GPU)"
echo "  lazy_bw_session         bw stays out of shell startup"
echo "  ops_scripts             Review fixes: escalation gate, maintenance window, installers, save order (fakes)"
echo "  docker                  Docker container comprehensive tests (92 tests)"
echo "  all                     Run all tests (default)"
    echo ""
    echo "Docker Test Environment Variables:"
    echo "  USE_REAL_BITWARDEN=true Use real Bitwarden (requires BW_SESSION)"
    echo "  USE_REAL_GITHUB=true    Use real GitHub API (requires GH_TOKEN)"
    echo "  USE_REAL_AGE=true       Use real age encryption"
    echo ""
    echo "Examples:"
    echo "  $0                      Run all tests"
    echo "  $0 setup smoke          Run setup and smoke tests only"
    echo "  $0 --skip-docker        Run all tests except Docker"
    echo "  $0 --only env_loading   Run only env_loading tests"
    echo ""
}

# Parse arguments
QUIET=0
SKIP_DOCKER=0
SPECIFIC_TESTS=()

while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--help)
            show_help
            exit 0
            ;;
        -q|--quiet)
            QUIET=1
            shift
            ;;
        --skip-docker)
            SKIP_DOCKER=1
            shift
            ;;
        --only)
            if [[ -n "$2" ]]; then
                if [[ ! "$2" =~ ^($SUITE_PATTERN)$ ]]; then
                    echo "Error: unknown test suite '$2'"
                    show_help
                    exit 1
                fi
                SPECIFIC_TESTS=("$2")
                shift 2
            else
                echo "Error: --only requires a test suite name"
                exit 1
            fi
            ;;
        *)
            if [[ "$1" =~ ^($SUITE_PATTERN)$ ]]; then
                if [[ " ${SPECIFIC_TESTS[*]} " != " $1 " ]]; then
                    SPECIFIC_TESTS+=("$1")
                fi
                shift
            else
                echo "Unknown option: $1"
                show_help
                exit 1
            fi
            ;;
    esac
done

# Default to all tests if none specified
if [[ ${#SPECIFIC_TESTS[@]} -eq 0 ]]; then
    SPECIFIC_TESTS=(all)
fi

# Function to run a test suite
run_test_suite() {
    local suite_name="$1"
    local suite_script="$2"
    local total_suites=$3

    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}Running Test Suite $total_suites: $suite_name${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""

    TOTAL_SUITES=$((TOTAL_SUITES + 1))
    SUITE_NAMES+=("$suite_name")

    local start_time=$(date +%s)

    if [[ $QUIET -eq 1 ]]; then
        # Run quietly, capture output
        local output
        output=$(bash "$suite_script" 2>&1)
        local exit_code=$?
    else
        # Run with output
        bash "$suite_script"
        local exit_code=$?
    fi

    local end_time=$(date +%s)
    local duration=$((end_time - start_time))

    if [[ $exit_code -eq 0 ]]; then
        echo -e "${GREEN}✓ Test suite '$suite_name' PASSED${NC} (${duration}s)"
        PASSED_SUITES=$((PASSED_SUITES + 1))
        SUITE_RESULTS+=("PASS")
    else
        echo -e "${RED}✗ Test suite '$suite_name' FAILED${NC} (${duration}s)"
        FAILED_SUITES=$((FAILED_SUITES + 1))
        SUITE_RESULTS+=("FAIL")
    fi

    if [[ $QUIET -eq 1 && $exit_code -ne 0 ]]; then
        echo "$output"
    fi

    echo ""
}

# Get the script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Track which suites to run
run_setup=0
run_env_loading=0
run_full_setup=0
run_idempotency=0
run_smoke=0
run_sync_dotfiles=0
run_tmux_config=0
run_zerotier=0
run_oref_alert_monitor=0
run_p0_fixes=0
run_p1_fixes=0
run_p2_followups=0
run_security_fixes=0
run_runner_wiring=0
run_dead_scripts_removed=0
run_monitor_switch=0
run_monitor_switch_restore=0
run_sync_encrypted_units=0
run_bisync_run=0
run_storagebox_status=0
run_merkle_snap=0
run_resync_loop=0
run_mount_check=0
run_recover_script=0
run_install_binaries=0
run_setup_bootstrap=0
run_sync_env_flow=0
run_sync_dotfiles_conflicts=0
run_shell_libs=0
run_setup_steps=0
run_update_infrastructure=0
run_security_tools=0
run_secrets_off_argv=0
run_whatsapp_backup=0
run_small_tools=0
run_secrets_health=0
run_recover_hdd_rebuild=0
run_sync_encrypted_prompts=0
run_storagebox_mount_health=0
run_sysboard=0
run_log_sentinel=0
run_captcha_solver=0
run_yad2_watch=0
run_fsrv=0
run_assi_sandbox=0
run_gpu_box=0
run_lazy_bw_session=0
run_ops_scripts=0
run_docker=0

# Determine which suites to run
for test in "${SPECIFIC_TESTS[@]}"; do
    case $test in
        all)
            run_setup=1
            run_env_loading=1
            run_full_setup=1
            run_idempotency=1
            run_smoke=1
            run_sync_dotfiles=1
            run_tmux_config=1
            run_zerotier=1
            run_oref_alert_monitor=1
            run_p0_fixes=1
            run_p1_fixes=1
            run_p2_followups=1
            run_security_fixes=1
            run_runner_wiring=1
            run_dead_scripts_removed=1
            run_monitor_switch=1
            run_monitor_switch_restore=1
            run_sync_encrypted_units=1
            run_bisync_run=1
            run_storagebox_status=1
            run_merkle_snap=1
            run_resync_loop=1
            run_mount_check=1
            run_recover_script=1
            run_install_binaries=1
            run_setup_bootstrap=1
            run_sync_env_flow=1
            run_sync_dotfiles_conflicts=1
            run_shell_libs=1
            run_setup_steps=1
            run_update_infrastructure=1
            run_security_tools=1
            run_secrets_off_argv=1
            run_whatsapp_backup=1
            run_small_tools=1
            run_secrets_health=1
            run_recover_hdd_rebuild=1
            run_sync_encrypted_prompts=1
            run_storagebox_mount_health=1
            run_sysboard=1
            run_log_sentinel=1
            run_captcha_solver=1
            run_yad2_watch=1
            run_fsrv=1
            run_assi_sandbox=1
            run_gpu_box=1
            run_lazy_bw_session=1
            run_ops_scripts=1
            run_docker=1
            break
            ;;
        setup)                run_setup=1 ;;
        env_loading)          run_env_loading=1 ;;
        full_setup)           run_full_setup=1 ;;
        idempotency)          run_idempotency=1 ;;
        smoke)                run_smoke=1 ;;
        sync_dotfiles)        run_sync_dotfiles=1 ;;
        tmux_config)          run_tmux_config=1 ;;
        zerotier)             run_zerotier=1 ;;
        oref_alert_monitor)   run_oref_alert_monitor=1 ;;
        p0_fixes)             run_p0_fixes=1 ;;
        p1_fixes)             run_p1_fixes=1 ;;
        p2_followups)         run_p2_followups=1 ;;
        security_fixes)       run_security_fixes=1 ;;
        runner_wiring)        run_runner_wiring=1 ;;
        dead_scripts_removed) run_dead_scripts_removed=1 ;;
        monitor_switch)        run_monitor_switch=1 ;;
        monitor_switch_restore) run_monitor_switch_restore=1 ;;
        sync_encrypted_units)  run_sync_encrypted_units=1 ;;
        bisync_run)  run_bisync_run=1 ;;
        storagebox_status) run_storagebox_status=1 ;;
        merkle_snap) run_merkle_snap=1 ;;
        resync_loop) run_resync_loop=1 ;;
        mount_check) run_mount_check=1 ;;
        recover_script) run_recover_script=1 ;;
        install_binaries)  run_install_binaries=1 ;;
        setup_bootstrap) run_setup_bootstrap=1 ;;
        sync_env_flow)    run_sync_env_flow=1 ;;
        sync_dotfiles_conflicts) run_sync_dotfiles_conflicts=1 ;;
        shell_libs) run_shell_libs=1 ;;
        setup_steps) run_setup_steps=1 ;;
        update_infrastructure) run_update_infrastructure=1 ;;
        security_tools) run_security_tools=1 ;;
        secrets_off_argv) run_secrets_off_argv=1 ;;
        whatsapp_backup) run_whatsapp_backup=1 ;;
        small_tools) run_small_tools=1 ;;
        secrets_health) run_secrets_health=1 ;;
        recover_hdd_rebuild) run_recover_hdd_rebuild=1 ;;
        sync_encrypted_prompts) run_sync_encrypted_prompts=1 ;;
        storagebox_mount_health) run_storagebox_mount_health=1 ;;
        sysboard)              run_sysboard=1 ;;
        log_sentinel)          run_log_sentinel=1 ;;
        captcha_solver)        run_captcha_solver=1 ;;
        yad2_watch)            run_yad2_watch=1 ;;
        fsrv)                  run_fsrv=1 ;;
        assi_sandbox)          run_assi_sandbox=1 ;;
        gpu_box)               run_gpu_box=1 ;;
        lazy_bw_session)       run_lazy_bw_session=1 ;;
        ops_scripts)           run_ops_scripts=1 ;;
        docker)               run_docker=1 ;;
    esac
done

# Skip docker if requested
if [[ $SKIP_DOCKER -eq 1 ]]; then
    run_docker=0
fi

# Counter for suite numbering
suite_counter=0

echo -e "${BOLD}========================================"
echo "Environment Repository Test Suite"
echo "========================================${NC}"
echo ""

# Run test suites
if [[ $run_setup -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Setup" "$SCRIPT_DIR/setup_test.sh" "$suite_counter"
fi

if [[ $run_env_loading -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Environment Loading" "$SCRIPT_DIR/env_loading_test.sh" "$suite_counter"
fi

if [[ $run_full_setup -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Full Setup Integration" "$SCRIPT_DIR/full_setup_test.sh" "$suite_counter"
fi

if [[ $run_idempotency -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Idempotency" "$SCRIPT_DIR/idempotency_test.sh" "$suite_counter"
fi

if [[ $run_smoke -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Smoke Tests" "$SCRIPT_DIR/smoke_test.sh" "$suite_counter"
fi

if [[ $run_sync_dotfiles -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Sync Dotfiles" "$SCRIPT_DIR/sync_dotfiles_test.sh" "$suite_counter"
fi

if [[ $run_tmux_config -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Tmux Config" "$SCRIPT_DIR/test_tmux_config.sh" "$suite_counter"
fi

if [[ $run_zerotier -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Zerotier" "$SCRIPT_DIR/zerotier_test.sh" "$suite_counter"
fi

if [[ $run_oref_alert_monitor -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Oref Alert Monitor" "$SCRIPT_DIR/test_oref_alert_monitor.sh" "$suite_counter"
fi

if [[ $run_p0_fixes -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "P0 Fixes" "$SCRIPT_DIR/p0_fixes_test.sh" "$suite_counter"
fi

if [[ $run_p1_fixes -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "P1 Fixes" "$SCRIPT_DIR/p1_fixes_test.sh" "$suite_counter"
fi

if [[ $run_p2_followups -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "P2 Follow-ups" "$SCRIPT_DIR/p2_followups_test.sh" "$suite_counter"
fi

if [[ $run_security_fixes -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Security Fixes" "$SCRIPT_DIR/security_fixes_test.sh" "$suite_counter"
fi

if [[ $run_runner_wiring -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Runner Wiring" "$SCRIPT_DIR/runner_wiring_test.sh" "$suite_counter"
fi

if [[ $run_dead_scripts_removed -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Dead Scripts Removed" "$SCRIPT_DIR/dead_scripts_removed_test.sh" "$suite_counter"
fi

if [[ $run_monitor_switch -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Monitor Switch" "$SCRIPT_DIR/test_monitor_switch.sh" "$suite_counter"
fi

if [[ $run_monitor_switch_restore -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Monitor Switch Restore" "$SCRIPT_DIR/test_monitor_switch_restore.sh" "$suite_counter"
fi

if [[ $run_sync_encrypted_units -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Sync Encrypted Units" "$SCRIPT_DIR/test_sync_encrypted_units.sh" "$suite_counter"
fi

if [[ $run_bisync_run -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Bisync Runner" "$SCRIPT_DIR/test_bisync_run.sh" "$suite_counter"
fi

if [[ $run_storagebox_status -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "StorageBox Status" "$SCRIPT_DIR/test_status_update.sh" "$suite_counter"
fi

if [[ $run_merkle_snap -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Merkle Snapshot" "$SCRIPT_DIR/test_merkle_snap.sh" "$suite_counter"
fi

if [[ $run_resync_loop -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Resync Loop" "$SCRIPT_DIR/test_resync_persistence.sh" "$suite_counter"
fi

if [[ $run_mount_check -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Mount Check" "$SCRIPT_DIR/test_mount_check.sh" "$suite_counter"
fi

if [[ $run_recover_script -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Recover Script" "$SCRIPT_DIR/test_recover_script.sh" "$suite_counter"
fi

if [[ $run_install_binaries -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Install Binaries" "$SCRIPT_DIR/test_install_binaries.sh" "$suite_counter"
fi

if [[ $run_setup_bootstrap -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Setup Bootstrap" "$SCRIPT_DIR/test_setup_bootstrap.sh" "$suite_counter"
fi

if [[ $run_sync_env_flow -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Sync Env Flow" "$SCRIPT_DIR/test_sync_env_flow.sh" "$suite_counter"
fi

if [[ $run_sync_dotfiles_conflicts -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Sync Dotfiles Conflicts" "$SCRIPT_DIR/test_sync_dotfiles_conflicts.sh" "$suite_counter"
fi

if [[ $run_shell_libs -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Shell Libs" "$SCRIPT_DIR/test_shell_libs.sh" "$suite_counter"
fi

if [[ $run_setup_steps -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Setup Steps" "$SCRIPT_DIR/test_setup_steps.sh" "$suite_counter"
fi

if [[ $run_update_infrastructure -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Update Infrastructure" "$SCRIPT_DIR/test_update_infrastructure.sh" "$suite_counter"
fi

if [[ $run_security_tools -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Security Tools" "$SCRIPT_DIR/test_security_tools.sh" "$suite_counter"
fi

if [[ $run_secrets_off_argv -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Secrets Off Argv" "$SCRIPT_DIR/test_secrets_off_argv.sh" "$suite_counter"
fi
if [[ $run_whatsapp_backup -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "WhatsApp Backup" "$SCRIPT_DIR/test_whatsapp_backup.sh" "$suite_counter"
fi
if [[ $run_small_tools -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Small Tools" "$SCRIPT_DIR/test_small_tools.sh" "$suite_counter"
fi

if [[ $run_secrets_health -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Secrets Health" "$SCRIPT_DIR/test_secrets_health.sh" "$suite_counter"
fi

if [[ $run_recover_hdd_rebuild -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Recover HDD Rebuild" "$SCRIPT_DIR/test_recover_hdd_rebuild.sh" "$suite_counter"
fi

if [[ $run_sync_encrypted_prompts -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Sync Encrypted Prompts" "$SCRIPT_DIR/test_sync_encrypted_prompts.sh" "$suite_counter"
fi

if [[ $run_storagebox_mount_health -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "StorageBox Mount Health" "$SCRIPT_DIR/storagebox_mount_health_test.sh" "$suite_counter"
fi

if [[ $run_sysboard -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Sysboard" "$SCRIPT_DIR/sysboard_test.sh" "$suite_counter"
fi

if [[ $run_log_sentinel -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Log Sentinel" "$SCRIPT_DIR/log_sentinel_test.sh" "$suite_counter"
fi

if [[ $run_captcha_solver -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Captcha Solver" "$SCRIPT_DIR/captcha_solver_test.sh" "$suite_counter"
fi

if [[ $run_yad2_watch -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Yad2 Watch" "$SCRIPT_DIR/yad2_watch_test.sh" "$suite_counter"
fi

if [[ $run_fsrv -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Fleet File Server" "$SCRIPT_DIR/fsrv_test.sh" "$suite_counter"
fi

if [[ $run_assi_sandbox -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Assi Sandbox Units" "$SCRIPT_DIR/assi_sandbox_test.sh" "$suite_counter"
fi

if [[ $run_gpu_box -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "GPU Box Scripts" "$SCRIPT_DIR/gpu_box_test.sh" "$suite_counter"
fi

if [[ $run_lazy_bw_session -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Lazy BW Session" "$SCRIPT_DIR/lazy_bw_session_test.sh" "$suite_counter"
fi

if [[ $run_ops_scripts -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))
    run_test_suite "Ops Scripts" "$SCRIPT_DIR/ops_scripts_test.sh" "$suite_counter"
fi

if [[ $run_docker -eq 1 ]]; then
    suite_counter=$((suite_counter + 1))

    if command -v docker &> /dev/null; then
        echo -e "${BLUE}========================================${NC}"
        echo -e "${BLUE}Running Test Suite $suite_counter: Docker${NC}"
        echo -e "${BLUE}========================================${NC}"
        echo ""

        TOTAL_SUITES=$((TOTAL_SUITES + 1))
        SUITE_NAMES+=("Docker")

        start_time=$(date +%s)

        DOCKERFILE="$SCRIPT_DIR/docker/Dockerfile.ubuntu"
        if [[ ! -f "$DOCKERFILE" ]]; then
            DOCKERFILE="$SCRIPT_DIR/docker_test/Dockerfile"
        fi

        ENV_DIR="$(dirname "$SCRIPT_DIR")"
        
        if [[ $QUIET -eq 1 ]]; then
            output=$(docker build -t env-test -f "$DOCKERFILE" "$ENV_DIR" 2>&1)
            build_exit_code=$?
        else
            docker build -t env-test -f "$DOCKERFILE" "$ENV_DIR"
            build_exit_code=$?
        fi

        if [[ $build_exit_code -eq 0 ]]; then
            if [[ $QUIET -eq 1 ]]; then
                output=$(docker run --rm env-test /home/testuser/env/tests/docker/run_tests.sh 2>&1)
                run_exit_code=$?
            else
                docker run --rm env-test /home/testuser/env/tests/docker/run_tests.sh
                run_exit_code=$?
            fi
            exit_code=$run_exit_code
        else
            exit_code=$build_exit_code
            if [[ $QUIET -eq 1 ]]; then
                echo "$output"
            fi
        fi

        end_time=$(date +%s)
        duration=$((end_time - start_time))

        if [[ $exit_code -eq 0 ]]; then
            echo -e "${GREEN}✓ Test suite 'Docker' PASSED${NC} (${duration}s)"
            PASSED_SUITES=$((PASSED_SUITES + 1))
            SUITE_RESULTS+=("PASS")
        else
            echo -e "${RED}✗ Test suite 'Docker' FAILED${NC} (${duration}s)"
            FAILED_SUITES=$((FAILED_SUITES + 1))
            SUITE_RESULTS+=("FAIL")
        fi

        docker rmi env-test &>/dev/null || true
        echo ""
    else
        echo -e "${YELLOW}⊘ Docker not available, skipping Docker tests${NC}"
        echo ""
    fi
fi

if [[ $TOTAL_SUITES -eq 0 ]]; then
    echo -e "${RED}No test suites were selected or all were skipped${NC}"
    exit 1
fi

# Print summary
echo -e "${BOLD}========================================"
echo "Test Suite Summary"
echo "========================================${NC}"
echo ""
echo "Total test suites: $TOTAL_SUITES"
echo -e "Passed: ${GREEN}$PASSED_SUITES${NC}"
echo -e "Failed: ${RED}$FAILED_SUITES${NC}"
echo ""

if [[ $TOTAL_SUITES -gt 0 ]]; then
    echo "Detailed Results:"
    echo "----------------"
    for i in "${!SUITE_NAMES[@]}"; do
        name="${SUITE_NAMES[$i]}"
        result="${SUITE_RESULTS[$i]}"
        if [[ "$result" == "PASS" ]]; then
            echo -e "  ${GREEN}✓${NC} $name"
        else
            echo -e "  ${RED}✗${NC} $name"
        fi
    done
    echo ""
fi

# Exit with appropriate code
if [[ $FAILED_SUITES -gt 0 ]]; then
    echo -e "${RED}${BOLD}Some test suites FAILED${NC}"
    exit 1
else
    echo -e "${GREEN}${BOLD}All test suites PASSED${NC}"
    exit 0
fi
