#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-all}"
case "$mode" in
    all|portable|native) ;;
    *) echo "error: Unknown preflight mode $mode" >&2; exit 2 ;;
esac
if [[ "$mode" == all || "$mode" == portable ]]; then
    for test in test_terminal_launcher test_device_claim test_embedded_share test_device_dav; do
        echo "=== $test ==="
        python3 "Tests/$test.py"
    done
    node --test Tests/test_ios_runner_report.cjs
    node --test Tests/test_chat_modules.cjs
    node Tests/test_webview_navigation.cjs
    node Tests/test_composer_submission.cjs ChatGPTWebView/Web/ChatHealth.swift
    node Tests/test_live_ui_inspection.cjs ChatGPTWebView/Web/ChatHealth.swift ChatGPTWebView/Web/LiveUIInspection.swift
    node --test cloud-watch/tests/*.test.mjs
fi
if [[ "$mode" == all || "$mode" == native ]]; then
    for test in test_ai_permissions test_reviewed_change test_scoped_reader test_command_bridge test_command_receipts test_provider_rules test_workspace_configuration test_extension_library; do
        echo "=== $test ==="
        python3 "Tests/$test.py"
    done
fi
