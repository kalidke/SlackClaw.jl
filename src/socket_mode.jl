"""
Slack Socket Mode (push) event loop.

Delivers Slack messages over a websocket: `apps.connections.open`
(app-level `xapp-` token) returns a short-lived `wss://` URL; Slack pushes
message events as envelopes. The read loop only parses, acks, and enqueues
(Slack's ack deadline is ~3s and redelivers unacked envelopes; any blocking
work in the read loop — even a rate-limit retry sleep — would starve the acks
of queued frames). A single FIFO consumer task routes events into the same
dispatch paths shared with the reconciliation poll; it must stay single so per-channel ts ordering
holds for cursor claims. The bot token and `chat.postMessage` reply path are
unchanged — Socket Mode is events-in only.

Delivery is at-least-once with gaps across disconnects, so the cursor machinery
(`last_ts`, per-thread `last_reply_ts`, `listen_last_ts`) is kept as a
reconciliation poll: `reconcile_messages!` runs on every (re)connect and every
`reconcile_interval_s`. The `claim_*!` cursor gates make socket dispatch,
reconciliation, and Slack redeliveries idempotent against each other.
"""

# Subtypes whose events carry a plain dispatchable message payload. Others
# (message_changed, message_deleted, channel_join, ...) have different shapes
# or semantics and are skipped — the reconciliation poll sees canonical
# history anyway.
const SOCKET_MESSAGE_SUBTYPES = ("", "thread_broadcast", "file_share")

# Backstop bound on events queued between the read loop and the dispatch
# consumer; put! blocks (re-applying backpressure to reads) only beyond this.
const SOCKET_EVENT_QUEUE_SIZE = 256

"""
    classify_socket_event(event, config, tracked_threads) -> (route::Symbol, msg)

Pure routing decision for a Socket Mode message event. Routes:

- `:primary`       — top-level message in the monitored channel
- `:thread_reply`  — reply inside a tracked thread
- `:thread_revive` — reply inside an UNtracked thread in the primary channel
                     (expired or never tracked); dispatch re-tracks it
- `:listen`        — top-level message in a configured listen channel
- `:ignore`        — everything else

Bot/self/empty filtering is NOT done here: the dispatcher applies
`should_process` after claiming the cursor, mirroring the poll paths (cursors
advance past bot messages too, which keeps reconciliation cheap).
"""
function classify_socket_event(event::AbstractDict, config::SlackClawConfig, tracked_threads)
    get(event, "type", "") == "message" || return (:ignore, nothing)
    get(event, "subtype", "") in SOCKET_MESSAGE_SUBTYPES || return (:ignore, nothing)
    ts = get(event, "ts", "")
    isempty(ts) && return (:ignore, nothing)

    msg = SlackMessage(ts, get(event, "user", ""), message_text(event),
                       get(event, "thread_ts", ""))
    ch = get(event, "channel", "")

    if !isempty(msg.thread_ts) && msg.thread_ts != msg.ts
        msg.thread_ts in tracked_threads && return (:thread_reply, msg)
        ch == config.slack_channel_id && return (:thread_revive, msg)
        return (:ignore, nothing)  # untracked-thread reply outside the primary channel
    end
    ch == config.slack_channel_id && return (:primary, msg)
    ch in config.listen_channel_ids && return (:listen, msg)
    return (:ignore, nothing)  # bot is in the channel but it's not configured
end

"""Route one Socket Mode message event into the regular dispatch paths."""
function route_socket_event!(state::MonitorState, event::AbstractDict)
    config = state.config
    # Every event of the primary channel goes to the channel log first, the
    # ones never dispatched (bot posts, edits, deletions) included
    append_channel_log(config, event)
    route, msg = classify_socket_event(event, config, keys(state.threads))
    route == :ignore && return nothing

    if route == :primary
        claim_primary!(state, msg.ts) || return nothing
        save_state!(state)
        should_process(msg, config, event) || return nothing
        dispatch_command!(state, msg)

    elseif route == :thread_reply
        session = get(state.threads, msg.thread_ts, nothing)
        session === nothing && return nothing
        session.channel_id == get(event, "channel", "") || return nothing
        claim_thread_reply!(state, session, msg.ts) || return nothing
        save_state!(state)
        should_process(msg, config, event) || return nothing
        dispatch_thread_reply!(state, msg, session)

    elseif route == :thread_revive
        # should_process runs BEFORE the claim, inverting the usual order: this
        # claim CREATES the session, and a bot/self message must never re-track
        # a thread — the bot's own trailing post into a just-expired thread
        # would otherwise resurrect it indefinitely.
        should_process(msg, config, event) || return nothing
        # No guard on the thread's own top-level message being unread: a parent
        # that never moves the primary cursor here (a `bot_message` webhook post)
        # or never runs (filtered) would leave the reply lost. A late parent
        # resumes the thread's session once the reply's run has ended, and is
        # told it was not run while that run is going (dispatch_command!).
        session = claim_thread_revive!(state, msg, get(event, "channel", ""))
        session === nothing && return nothing
        save_state!(state)
        dispatch_thread_reply!(state, msg, session)

    elseif route == :listen
        ch = get(event, "channel", "")
        claim_listen!(state, ch, msg.ts) || return nothing
        save_state!(state)
        should_process(msg, config, event) || return nothing
        ch_name = get!(state.channel_names, ch) do
            try
                get(slack_conversations_info(config, ch), "name", ch)
            catch
                ch
            end
        end
        dispatch_listen_command!(state, listen_attributed_message(msg, ch_name), ch_name)
    end
    return nothing
end

"""
Handle one websocket frame: parse, ack, and enqueue message events onto
`events` for the dispatch consumer. Does no Slack API work itself — the read
loop must never block on dispatch, or queued frames miss the ~3s ack deadline
and get redelivered. Returns `:ok` to keep reading or `:reconnect` when Slack
asks for the connection to be refreshed.
"""
function handle_socket_frame!(ws, raw, events::Channel)
    data = try
        JSON.parse(String(raw))
    catch
        @warn "SlackClaw: unparseable socket frame"
        return :ok
    end
    data isa AbstractDict || return :ok  # AbstractDict: JSON v1 parses objects as JSON.Object, not Dict
    t = get(data, "type", "")

    if t == "hello"
        @info "SlackClaw: Socket Mode connected" num_connections=get(data, "num_connections", 1)
        return :ok

    elseif t == "disconnect"
        reason = get(data, "reason", "")
        @info "SlackClaw: socket disconnect frame" reason
        # "warning" is ~1min advance notice — keep serving until the actual refresh
        return reason == "warning" ? :ok : :reconnect

    else
        # Ack FIRST, before any dispatch work (3s deadline; unacked envelopes
        # get redelivered).
        envelope_id = get(data, "envelope_id", "")
        if !isempty(envelope_id)
            HTTP.WebSockets.send(ws, JSON.json(Dict("envelope_id" => envelope_id)))
        end
        if t == "events_api"
            retry_attempt = get(data, "retry_attempt", 0)
            retry_attempt isa Integer && retry_attempt > 0 &&
                @info "SlackClaw: redelivered envelope (cursor dedup applies)" retry_attempt
            event = get(get(data, "payload", Dict()), "event", Dict())
            event isa AbstractDict && put!(events, event)
        end
        return :ok
    end
end

"""
Dispatch consumer: drains the event queue in FIFO order, offering each event
to every state in the fleet (a state's classifier ignores channels it doesn't
serve). Exactly one consumer must run — cursor claims assume per-channel ts
ordering, and an out-of-order claim would advance the cursor past an
undispatched message, losing it permanently (reconciliation never refetches
behind a cursor). Claude work still fans out via the `@async` pool inside the
dispatch functions; only the pre-dispatch API calls are serialized here.
"""
function socket_event_consumer!(states::Vector{MonitorState}, events::Channel)
    for event in events
        for st in states
            try
                route_socket_event!(st, event)
            catch e
                @error "SlackClaw socket dispatch error" exception=(e, catch_backtrace())
            end
        end
    end
end

"""Fire scheduled tasks/proactive checks and the periodic reconciliation poll."""
function socket_housekeeping!(state::MonitorState)
    config = state.config
    last_reconcile = time()
    while state.running
        try
            drain_pending!(state)  # first: a due follow-up waits behind them
            check_scheduled!(state)
            check_proactive!(state)
            if time() - last_reconcile >= config.reconcile_interval_s
                last_reconcile = time()
                reconcile_messages!(state)
            end
        catch e
            @error "SlackClaw housekeeping error" exception=(e, catch_backtrace())
        end
        for _ in 1:max(config.poll_interval_s, 1)
            state.running || break
            sleep(1)
        end
    end
end

"""
Socket Mode main loop for a fleet of monitor states sharing ONE websocket:
connect, read frames, reconnect with backoff. Slack load-balances an app's
events across its open sockets, so all channels of a workspace must be served
by exactly one connection — this loop is that connection. Runs until any
state's `running` flips false.
"""
function socket_fleet_loop!(states::Vector{MonitorState})
    config = states[1].config  # connection-level settings (app token) are fleet-wide
    housekeeping = [@async begin
        sleep((i - 1) * 7.0)  # stagger per-channel reconciles off each other
        socket_housekeeping!(st)
    end for (i, st) in enumerate(states)]
    events = Channel{AbstractDict}(SOCKET_EVENT_QUEUE_SIZE)
    consumer = @async socket_event_consumer!(states, events)
    backoff = 1.0

    fleet_running() = all(st -> st.running, states)

    try
        while fleet_running()
            connected = false
            try
                url = slack_apps_connections_open(config)
                HTTP.WebSockets.open(url) do ws
                    connected = true
                    backoff = 1.0
                    # Fill each channel's gap from before/between connections
                    for st in states
                        @async try
                            reconcile_messages!(st)
                        catch e
                            @error "SlackClaw reconcile error" exception=(e, catch_backtrace())
                        end
                    end
                    for raw in ws
                        fleet_running() || break
                        handle_socket_frame!(ws, raw, events) == :reconnect && break
                    end
                end
            catch e
                e isa InterruptException && rethrow()
                fleet_running() || break
                @error "SlackClaw socket error" exception=(e, catch_backtrace())
            end
            fleet_running() || break
            connected || (backoff = min(backoff * 2, 60.0))
            @info "SlackClaw: socket reconnecting in $(round(backoff; digits=1))s"
            sleep(backoff)
        end
    finally
        close(events)  # consumer drains what's queued, then exits
    end

    try
        wait(consumer)
    catch
    end
    for hk in housekeeping
        try
            wait(hk)
        catch
        end
    end
    return nothing
end

"""Single-channel Socket Mode is a fleet of one."""
socket_loop!(state::MonitorState) = socket_fleet_loop!([state])

"""
Validate that a fleet of configs can share one socket: same workspace
(bot/app token), a non-empty app token, unique primary channels, and no two
channels resolving to the same state file (last-writer-wins corruption).
"""
function validate_fleet(configs::Vector{SlackClawConfig})
    isempty(configs) && error("run_socket_fleet: empty config list")
    bot = configs[1].slack_bot_token
    app = configs[1].app_token
    for c in configs
        isempty(c.app_token) && error("run_socket_fleet: empty app_token for channel " *
                                      "$(c.slack_channel_id)")
        c.app_token == app || error("run_socket_fleet: mixed app tokens — one fleet " *
                                    "serves exactly one workspace app")
        c.slack_bot_token == bot || error("run_socket_fleet: mixed bot tokens — one " *
                                          "fleet serves exactly one workspace")
    end
    ids = [c.slack_channel_id for c in configs]
    length(unique(ids)) == length(ids) ||
        error("run_socket_fleet: duplicate primary channel_id in fleet")
    state_paths = [joinpath(c.repo_dir, c.state_file) for c in configs]
    length(unique(state_paths)) == length(state_paths) ||
        error("run_socket_fleet: two channels resolve to the same state file — " *
              "set a distinct state_file for channels sharing a repo_dir")
    # No status-file check: a run's status file names its channel and thread
    # (run_status_path), so channels sharing a repo_dir and status_file never collide
    return nothing
end

"""
    run_socket_fleet(configs::Vector{SlackClawConfig})

Blocking entry point serving MANY channels over ONE Socket Mode connection —
the correct shape for full-workspace push delivery. Each config gets its own
`MonitorState` (threads, persistence, scheduled tasks, proactive checks,
budgets); every inbound event is offered to every state, and states ignore
channels they don't serve. All configs must share the workspace's bot and app
tokens and resolve to distinct state files
(override `state_file` for channels sharing a `repo_dir`).
"""
function run_socket_fleet(configs::Vector{SlackClawConfig})
    validate_fleet(configs)
    crash_log = joinpath(configs[1].repo_dir, ".slackclaw_crash.log")
    try
        states = MonitorState[]
        try
            for c in configs
                push!(states, start_monitor(c))
            end
            @info "SlackClaw: fleet up — $(length(states)) channel(s) on one socket"
            socket_fleet_loop!(states)
        catch e
            e isa InterruptException || rethrow()
        finally
            for st in states
                try
                    stop_monitor!(st)
                catch
                end
            end
        end
    catch e
        open(crash_log, "a") do io
            println(io, "\n=== FLEET CRASH $(Dates.now()) ===")
            showerror(io, e, catch_backtrace())
            println(io)
        end
        @error "SlackClaw fleet crashed — see $crash_log"
        rethrow()
    end
    return nothing
end
