#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for test in test_ai_permissions test_device_claim test_reviewed_change test_scoped_reader test_embedded_share test_device_dav test_command_bridge test_command_receipts test_provider_rules; do
    echo "=== $test ==="
    python3 "Tests/$test.py"
done
node Tests/test_composer_submission.cjs ChatGPTWebView/Web/ChatHealth.swift
