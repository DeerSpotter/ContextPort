# Diagnostic Console

Inspired by [Antoine](https://github.com/NSAntoine/Antoine), whose supplied IPA identifies version 1.3.1 and declares the JSON-based .antoinelog document format. This is an independent implementation, not a copy of the IPA executable or private logging API.

Open ContextPort Workspace → Diagnostic Console, or Server tools → Diagnostic Console. Live capture is explicitly started and uses Apple's public OSLogStore current-process scope, with a three-second refresh interval only while the view is visible and active. Each snapshot reads at most 2,000 entries from a 60-second window and displays up to 500 log messages; limits are reported. It is not a complete system-wide live stream. No background location permission, new entitlement, privileged daemon, or private framework is added.

Use Find ContextPort crash reports to list up to 30 matching regular .ips files in /var/mobile/Library/Logs/CrashReporter, subject to existing device access. Tap a report to open it. The document picker also imports .ips, UTF-8 logs, JSON and .antoinelog captures, up to 4 MiB. JSON supports top-level arrays, arrays under logs/entries/messages, or a single object; raw fields remain searchable within documented limits. Exact compatibility with all Antoine export variants is unverified. Imported text retains the first 500 lines, and JSON displays up to 500 records, with per-record limits. Errors and truncation are visible.

Filter by message, source, subsystem, category, process/PID fields when present, or level. Tap a row for details. Share filtered excerpts or edit a bounded excerpt in a review sheet and prepare it as a chat draft using the existing handoff. No automatic export, continuous chat transmission, or arbitrary device-wide log collection. Imported logs can contain sensitive data; review before sharing.

Device acceptance: start and stop capture, verify updates only in foreground, filter a known log, inspect actual ContextPort Rootless crash reports, import a real Antoine export and confirm displayed fields, and verify draft handoff with review. Native compilation and iOS runtime compatibility remain unverified.
