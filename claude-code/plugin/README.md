# Coralogix ROI hooks

Sends one OpenTelemetry span to Coralogix on each Claude Code session event, with the session ID, the Git repository, and the branch. Coralogix Code Agents ROI uses the branch to tie the cost of a session to its pull request and to the Jira or Linear item in the branch name.

The hooks read the Coralogix endpoint and Send-Your-Data key from the Claude Code telemetry settings, so set up [Claude Code telemetry](https://coralogix.com/docs/integrations/ai-observability/claude/claude-code/) first. They run on macOS, Windows, and Linux. On Linux they need `curl`, and `jq` or `python3`. Claude Code cloud sessions need [two more settings](https://github.com/coralogix/ai-agent-instrumentation/tree/master/claude-code#session-spans-hook-macos-linux--windows).

See [Claude Code hooks for Code Agents ROI](https://coralogix.com/docs/integrations/ai-observability/claude/claude-code-hooks/).
