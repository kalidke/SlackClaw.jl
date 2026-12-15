"""
Configuration for SlackClaw monitor.

All fields have sensible defaults. `slack_bot_token`, `slack_channel_id`, and
`app_token` default to reading `SLACK_BOT_TOKEN` / `SLACK_CHANNEL_ID` /
`SLACK_APP_TOKEN` from the environment. `app_token` is required — SlackClaw
delivers messages exclusively over Slack Socket Mode. Run `SlackClaw.setup()`
to provision the app and tokens.
"""
Base.@kwdef mutable struct SlackClawConfig
    slack_bot_token::String = ENV["SLACK_BOT_TOKEN"]
    slack_channel_id::String = ENV["SLACK_CHANNEL_ID"]
    app_token::String = get(ENV, "SLACK_APP_TOKEN", "")  # app-level xapp- token, REQUIRED (connections:write)
    reconcile_interval_s::Int = 300     # gap-fill reconciliation poll cadence
    poll_interval_s::Int = 10           # background housekeeping cadence (scheduled/proactive + reconcile tick)
    repo_dir::String = pwd()
    max_budget_usd::Float64 = 0.0  # 0 = no limit flag passed
    model::String = ""              # empty = use CLI default
    claude_timeout_s::Int = 3600
    claude_max_retries::Int = 2             # retry a transient non-zero exit (rate limit/overload) this many times
    claude_retry_backoff_s::Float64 = 3.0   # base backoff between retries (grows exponentially)
    max_turns::Int = 30
    permission_mode::String = "auto"    # claude --permission-mode: auto (classifier), acceptEdits,
                                        # bypassPermissions, manual, dontAsk, plan. "auto" trusts the repo
                                        # + its remotes but NOT slack.com — an upload helper post may be
                                        # judged exfiltration unless the deploying account's settings add an
                                        # autoMode.environment trust block. Caveat when adding one: setting
                                        # autoMode.environment REPLACES the ~20 shipped default rules rather
                                        # than extending them (a partial block silently drops e.g. 'Trusted
                                        # repo', breaking git push) — merge with the output of
                                        # `claude auto-mode defaults`. Set "bypassPermissions" to restore
                                        # the pre-0.7 unrestricted behavior for a channel that needs it.
    allowed_tools::Vector{String} = String[]
    child_env_passthrough::Vector{String} = String[]  # environment variables the claude child gets on top of
                                        # the allow list (CHILD_ENV_NAMES, CHILD_ENV_PREFIXES), by exact name.
                                        # A Slack token or webhook URL never passes (filtered_child_env).
    auto_memory::Bool = false           # Claude Code's auto memory in runs. Off (CLAUDE_CODE_DISABLE_AUTO_MEMORY=1):
                                        # Claude Code neither loads the repo's memory index into a run nor tells it
                                        # to save memories there (a prompt can still have it write files there).
                                        # On: runs load the index and are told to save to it. Applies to new
                                        # threads: a thread keeps the instructions its conversation started with.
    max_concurrent_tasks::Int = 5
    max_active_threads::Int = 3
    max_thread_idle_s::Int = 604800     # drop tracked threads idle this long (7d; 0 = never)
    max_continue::Int = 10              # max consecutive [CONTINUE] before forced stop
    system_prompt::String = """Your responses are posted to a Slack channel as threaded replies. Keep under 2000 chars. Be concise and direct. Do NOT use markdown — Slack does not render it. Use Slack-native formatting: *bold*, _italic_, `code`, ```code blocks```. No headers (#), no dash-bullet lists. URLs work fine as plain text. If a task will take more than a few seconds, first reply with a brief message explaining what you are about to do and what the user should expect."""
    agent_directives::Bool = true       # enable [CONTINUE]/[SCHEDULE] directives
    allow_skip::Bool = false            # honor an exact "[SKIP]" reply on the primary/thread path (post nothing).
                                        # The mechanism only — instruct Claude about the convention via system_prompt.
    announce_startup::Bool = false      # post the start/stop banners to the primary channel. Off by default:
                                        # under supervised restarts (systemd Restart=) a crash-loop spams the channel.
    state_file::String = ".slackclaw_state.json"  # persistence file in repo_dir (override when channels share a repo_dir)
    status_file::String = ".slackclaw_status"  # each run's status file is <status_file>.<channel>.<thread ts>
                                        # in repo_dir, named to the child as SLACKCLAW_STATUS (run_status_path)
    status_poll_s::Int = 30             # how often to check status file during execution
    bot_user_id::String = ""
    listen_channel_ids::Vector{String} = String[]  # channels to poll (listen-only, respond in primary)
    proactive_enabled::Bool = false                 # enable periodic proactive checks
    proactive_prompt::String = ""                   # prompt with suggestions for proactive actions
    proactive_interval_s::Int = 3600                # seconds between proactive checks (default 1h)
    event_log::String = ""              # channel log: when set, every message event the socket delivers for the
                                        # primary channel (posts by anyone, the bot's own included, edits,
                                        # deletions) is appended as one JSON line to this file in repo_dir
                                        # (channel_log_record). Runs read it to know what other threads said.
    queue_busy::Bool = false            # a message that arrives while its thread has a run, or while every slot is
                                        # taken, waits in state.pending (saved) and runs when both are free, instead
                                        # of a "Still working"/"Busy" reply that drops it. Each run is told a file
                                        # (SLACKCLAW_HANDLED) where it lists the ts of waiting messages it answered.
    keep_expired_sessions::Bool = false # an expired thread keeps its Claude session id (state.archived): a reply
                                        # that revives it resumes that conversation instead of starting fresh
    merge_followups_s::Int = 0          # with queue_busy: a top-level message posted within this many seconds of
                                        # the same person's previous top-level message continues that one's thread
                                        # (waits for its run, or resumes its session) instead of starting a new
                                        # one; logged as a "merge" line in event_log. 0 = off
end
