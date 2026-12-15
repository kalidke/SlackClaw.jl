"""
Timer-based Slack polling loop with agent-loop dispatch.
Supports [CONTINUE]/[SCHEDULE] directives and status file watching.
"""

"""Track a conversation thread's Claude session."""
mutable struct ThreadSession
    thread_ts::String
    session_id::String
    last_reply_ts::String  # newest reply we've seen in this thread
    created::Float64       # time() of the last run recorded (track_thread!), for expiry and the cap
    channel_id::String     # which channel this thread lives in
end

"""A scheduled future invocation. `deferred` marks one that came due but had to
wait (its thread was running, or no slot was free): it is kept across a restart
even once its time has passed, where a follow-up that never came due is not."""
mutable struct ScheduledTask
    thread_ts::String
    session_id::String
    prompt::String
    due_at::Float64  # time() when this should fire
    deferred::Bool
end

ScheduledTask(thread_ts, session_id, prompt, due_at) =
    ScheduledTask(thread_ts, session_id, prompt, due_at, false)

"""
A user message waiting for its run (`queue_busy`): it arrived while its thread
had a run, while every slot was taken, or behind others that waited
([`must_wait`](@ref)). `prompt` is the sender-attributed
text only; the dispatcher's notes are added when it runs
([`pending_prompt`](@ref)), since what the thread holds by then decides them.
`thread_ts` is the message's own ts for a top-level message.
"""
struct PendingMessage
    thread_ts::String
    ts::String
    prompt::String
    channel_id::String
end

"""
Runtime state of a monitor: cursors, tracked threads, scheduled tasks, and
the active task list. Created by [`start_monitor`](@ref); persisted to
`.slackclaw_state.json` in `repo_dir` across restarts.
"""
mutable struct MonitorState
    config::SlackClawConfig
    last_ts::String
    running::Bool
    active_tasks::Vector{Task}
    timer::Union{Timer,Nothing}
    threads::Dict{String,ThreadSession}  # thread_ts -> session
    busy_threads::Dict{String,Float64}   # thread_ts -> start time()
    scheduled::Vector{ScheduledTask}     # pending scheduled tasks
    listen_last_ts::Dict{String,String}  # channel_id -> last_ts for listen channels
    channel_names::Dict{String,String}   # channel_id -> display name (cached)
    last_proactive::Float64              # time() of last proactive check
    dispatch_lock::ReentrantLock         # guards cursor claims (socket events vs reconcile poll)
    pending::Vector{PendingMessage}      # messages waiting for their run (queue_busy), oldest first
    archived::Dict{String,String}        # expired thread_ts -> its session id (keep_expired_sessions)
end

# The state without the queue and the archive (both empty)
MonitorState(config, last_ts, running, active_tasks, timer, threads, busy_threads, scheduled,
             listen_last_ts, channel_names, last_proactive, dispatch_lock) =
    MonitorState(config, last_ts, running, active_tasks, timer, threads, busy_threads, scheduled,
                 listen_last_ts, channel_names, last_proactive, dispatch_lock,
                 PendingMessage[], Dict{String,String}())

"""Expired sessions kept at most (`keep_expired_sessions`); the oldest threads go first."""
const MAX_ARCHIVED_SESSIONS = 2000

const SLACK_MAX_TEXT = 3900
const MAX_RESPONSE_CHUNKS = 10
const STATE_FILE = ".slackclaw_state.json"

"""Reply token by which Claude declines to post (listen relevance, proactive, and — when
`allow_skip` is set — the primary/thread path)."""
const SKIP_TOKEN = "[SKIP]"

"""
    should_skip_response(text, allow_skip) -> Bool

Whether a primary/thread-path response should be silently dropped. Requires an
EXACT match (`strip(text) == SKIP_TOKEN`), unlike the [`is_decline`](@ref)
containment checks on the listen and proactive paths: there a false positive
only suppresses optional chatter, but here it would eat a real answer in the
user's own channel — e.g. a reply that legitimately opens by quoting the token
while explaining this feature. Missing a skip is cheap; eating an answer is not.
"""
should_skip_response(text::AbstractString, allow_skip::Bool) =
    allow_skip && strip(text) == SKIP_TOKEN

"""
    is_decline(text) -> Bool

Whether a listen/proactive response declines to post: CONTAINMENT match
(`occursin(SKIP_TOKEN, text)`). Models reliably narrate a decline and leave the
token at the END ("…nothing new to report. [SKIP]"), which the old prefix check
posted verbatim as channel spam — and prompt hardening empirically failed to
stop it. On these two paths the cost asymmetry is the OPPOSITE of
[`should_skip_response`](@ref): a false positive merely suppresses an optional
post (silent, cheap), a false negative is user-visible spam.
"""
is_decline(text::AbstractString) = occursin(SKIP_TOKEN, text)

# --- Persistence ---

"""Save full monitor state (threads, last_ts, scheduled tasks) to disk."""
function save_state!(state::MonitorState)
    path = joinpath(state.config.repo_dir, state.config.state_file)
    threads_data = Dict{String,Any}()
    for (ts, s) in state.threads
        threads_data[ts] = Dict(
            "thread_ts" => s.thread_ts,
            "session_id" => s.session_id,
            "last_reply_ts" => s.last_reply_ts,
            "created" => s.created,
            "channel_id" => s.channel_id,
        )
    end
    scheduled_data = [Dict(
        "thread_ts" => s.thread_ts,
        "session_id" => s.session_id,
        "prompt" => s.prompt,
        "due_at" => s.due_at,
        "deferred" => s.deferred,
    ) for s in state.scheduled]
    pending_data = [Dict(
        "thread_ts" => p.thread_ts,
        "ts" => p.ts,
        "prompt" => p.prompt,
        "channel_id" => p.channel_id,
    ) for p in state.pending]
    data = Dict(
        "last_ts" => state.last_ts,
        "threads" => threads_data,
        "scheduled" => scheduled_data,
        "listen_last_ts" => state.listen_last_ts,
        "last_proactive" => state.last_proactive,
        "pending" => pending_data,
        "archived" => state.archived,
    )
    open(path, "w") do io
        JSON.print(io, data)
    end
end

"""Load persisted state from disk. Returns (threads, last_ts, scheduled, listen_last_ts, last_proactive, pending, archived)."""
function load_state(config::SlackClawConfig)
    path = joinpath(config.repo_dir, config.state_file)
    threads = Dict{String,ThreadSession}()
    last_ts = ""
    scheduled = ScheduledTask[]
    listen_last_ts = Dict{String,String}()
    last_proactive = 0.0
    pending = PendingMessage[]
    archived = Dict{String,String}()

    # Migrate old threads-only file if it exists
    old_path = joinpath(config.repo_dir, ".slackclaw_threads.json")
    if !isfile(path) && isfile(old_path)
        try
            data = JSON.parsefile(old_path)
            for (ts, d) in data
                threads[ts] = ThreadSession(
                    d["thread_ts"], d["session_id"],
                    d["last_reply_ts"], d["created"],
                    config.slack_channel_id)
            end
            @info "SlackClaw: migrated $(length(threads)) thread(s) from old format"
            return threads, last_ts, scheduled, listen_last_ts, last_proactive, pending, archived
        catch; end
    end

    isfile(path) || return threads, last_ts, scheduled, listen_last_ts, last_proactive, pending, archived
    try
        data = JSON.parsefile(path)
        last_ts = get(data, "last_ts", "")
        last_proactive = get(data, "last_proactive", 0.0)
        for (ts, d) in get(data, "threads", Dict())
            threads[ts] = ThreadSession(
                d["thread_ts"], d["session_id"],
                d["last_reply_ts"], d["created"],
                get(d, "channel_id", config.slack_channel_id))
        end
        now = time()
        for d in get(data, "scheduled", [])
            due = d["due_at"]
            deferred = get(d, "deferred", false) === true
            # Skip follow-ups whose time passed while the monitor was down; keep
            # one that came due and was waiting for its thread, for up to a day
            # (after a longer stop it would fire at once in a stale thread)
            due > now || (deferred && now - due < 86400) || continue
            push!(scheduled, ScheduledTask(
                d["thread_ts"], d["session_id"], d["prompt"], due, deferred))
        end
        for (ch, ts) in get(data, "listen_last_ts", Dict())
            listen_last_ts[ch] = ts
        end
        for d in get(data, "pending", [])
            push!(pending, PendingMessage(d["thread_ts"], d["ts"], d["prompt"], d["channel_id"]))
        end
        # Once the channel turns keep_expired_sessions off, the ids kept so far are
        # dropped: no expired thread resumes
        if config.keep_expired_sessions
            for (th, sid) in get(data, "archived", Dict())
                archived[th] = sid
            end
        end
        @info "SlackClaw: loaded state — $(length(threads)) thread(s), $(length(scheduled)) scheduled task(s), last_ts=$last_ts"
    catch e
        @warn "SlackClaw: failed to load state file" exception=e
    end
    return threads, last_ts, scheduled, listen_last_ts, last_proactive, pending, archived
end

# --- Utilities ---

"""Format a Unix timestamp as a Slack-compatible ts string (no scientific notation)."""
function slack_ts_now()
    t = time()
    secs = floor(Int, t)
    frac = round(Int, (t - secs) * 1_000_000)
    return string(secs, ".", lpad(frac, 6, '0'))
end

"""
    chunk_text(text, limit=SLACK_MAX_TEXT) -> Vector{String}

Split text into chunks of at most `limit` characters, preferring to break at a
newline when one falls in the latter half of the window. Whitespace-only
chunks are dropped.
"""
function chunk_text(text::AbstractString, limit::Int=SLACK_MAX_TEXT)
    chunks = String[]
    rest = String(text)
    while length(rest) > limit
        window = first(rest, limit)
        nl = findlast('\n', window)
        take = (nl !== nothing && length(window[1:nl]) > limit ÷ 2) ? length(window[1:nl]) : limit
        chunk = String(rstrip(first(rest, take)))
        isempty(chunk) || push!(chunks, chunk)
        rest = lstrip(chop(rest; head=take, tail=0), '\n')
    end
    isempty(strip(rest)) || push!(chunks, String(rest))
    return chunks
end

"""Post a response to Slack, splitting long text across multiple thread messages."""
function post_response(config::SlackClawConfig, text::AbstractString, thread_ts::AbstractString;
                       channel_id::AbstractString=config.slack_channel_id)
    chunks = chunk_text(text)
    if length(chunks) > MAX_RESPONSE_CHUNKS
        chunks = chunks[1:MAX_RESPONSE_CHUNKS]
        chunks[end] *= "\n\n_(truncated after $(MAX_RESPONSE_CHUNKS) messages)_"
    end
    n = length(chunks)
    for (i, chunk) in enumerate(chunks)
        body = n > 1 ? "_($i/$n)_\n$chunk" : chunk
        slack_post_message(config, body; thread_ts, channel_id)
    end
end

# --- Cursor claims ---
# Shared dedup gate between the poll/reconcile paths and Socket Mode dispatch:
# atomically compare a message ts against its cursor and advance it. A message
# is dispatched only by whichever path claims it first; redeliveries and
# reconcile/socket overlap are dropped here.

"""Claim a top-level message against the primary-channel cursor. Returns false if already seen."""
function claim_primary!(state::MonitorState, ts::AbstractString)
    lock(state.dispatch_lock) do
        ts > state.last_ts || return false
        state.last_ts = ts
        return true
    end
end

"""
Claim a thread reply against the session's reply cursor. Fails when `session` is
no longer the thread's tracked entry (it expired, or was re-tracked, while the
caller held it across a yield): its cursor is dead, and a claim on it would
dispatch a reply the live entry may already have.
"""
function claim_thread_reply!(state::MonitorState, session::ThreadSession, ts::AbstractString)
    lock(state.dispatch_lock) do
        get(state.threads, session.thread_ts, nothing) === session || return false
        ts > session.last_reply_ts || return false
        session.last_reply_ts = ts
        return true
    end
end

"""
Claim a user reply that arrived in an expired/untracked thread by atomically
re-tracking it. Creates a fresh `ThreadSession` — empty Claude `session_id`,
since the expired session's context is gone; the reply starts a new session in
the same Slack thread — with `last_reply_ts = msg.ts`, so a redelivery of this
message routes as `:thread_reply` and fails `claim_thread_reply!`. Returns the
new session, or `nothing` when the thread is already tracked (another delivery
won the race). With `keep_expired_sessions`, a thread whose session id was
kept at expiry gets that id back (taken out of `state.archived`), so the reply
resumes the conversation; a resume the CLI refuses runs fresh as anywhere.
"""
function claim_thread_revive!(state::MonitorState, msg::SlackMessage, channel_id::AbstractString)
    lock(state.dispatch_lock) do
        haskey(state.threads, msg.thread_ts) && return nothing
        sid = something(pop!(state.archived, msg.thread_ts, nothing), "")
        session = ThreadSession(msg.thread_ts, sid, msg.ts, time(), String(channel_id))
        state.threads[msg.thread_ts] = session
        return session
    end
end

"""Claim a listen-channel message against that channel's cursor."""
function claim_listen!(state::MonitorState, ch_id::AbstractString, ts::AbstractString)
    lock(state.dispatch_lock) do
        ts > get(state.listen_last_ts, ch_id, "") || return false
        state.listen_last_ts[ch_id] = ts
        return true
    end
end

# --- Status file watching ---

"""
    run_status_path(config, channel_id, thread_ts) -> String

The status file of the run in thread `thread_ts` of channel `channel_id`:
`<status_file>.<channel>.<thread ts>` in `repo_dir`, named to the child as
`SLACKCLAW_STATUS`. A thread has one run at a time, so two runs never share a
status file, in one channel or across fleet channels that share a `repo_dir`.
The path is absolute: the child starts in `repo_dir`, so a path relative to the
monitor's folder would name a different file there.
"""
run_status_path(config::SlackClawConfig, channel_id::AbstractString, thread_ts::AbstractString) =
    status_prefix(config, channel_id) * replace(thread_ts, r"[^0-9.]" => "_")

"""The absolute path every status file of channel `channel_id` starts with: `<repo_dir>/<status_file>.<channel>.`"""
status_prefix(config::SlackClawConfig, channel_id::AbstractString) =
    joinpath(abspath(config.repo_dir),
             string(config.status_file, ".", replace(channel_id, r"[^A-Za-z0-9]" => "_"), "."))

"""
    sweep_status_files(config) -> Int

Remove the status and handled files that runs in the monitor's primary channel
left in `repo_dir` when the monitor stopped mid-run, so none lingers in a channel's
repository (where a run's `git add -A` would commit it). Called at start, before
any run. Only names SlackClaw makes go: `<status_file>.<channel>.<thread ts>`,
with or without `.handled` ([`run_handled_path`](@ref)), for this channel,
nothing else (a backup beside one stays), so fleet channels
sharing a `repo_dir`, and a channel moved to another monitor, keep theirs.
Returns how many were removed; an error is logged.
"""
function sweep_status_files(config::SlackClawConfig)
    prefix = status_prefix(config, config.slack_channel_id)
    dir, base = dirname(prefix), basename(prefix)
    n = 0
    try
        isdir(dir) || return 0
        for f in readdir(dir)
            p = joinpath(dir, f)
            if startswith(f, base) && occursin(r"^[0-9]+\.[0-9]{6}(\.handled)?$", f[ncodeunits(base)+1:end]) && isfile(p)
                rm(p; force=true)
                n += 1
            end
        end
    catch e
        @error "SlackClaw: status file sweep failed" exception=(e, catch_backtrace())
    end
    n > 0 && @info "SlackClaw: removed $n status file(s) left by earlier runs"
    return n
end

"""Watch a run's status file (`path`) during Claude execution, posting updates to its thread."""
function watch_status_file(config::SlackClawConfig, thread_ts::String, stop::Ref{Bool};
                           channel_id::String=config.slack_channel_id,
                           path::String=run_status_path(config, channel_id, thread_ts))
    last_content = ""
    while !stop[]
        for _ in 1:config.status_poll_s
            stop[] && return
            sleep(1)
        end
        stop[] && return  # the run ended during the last sleep
        try
            isfile(path) || continue
            content = strip(read(path, String))
            if !isempty(content) && content != last_content
                last_content = content
                slack_post_message(config, "_Status: $(content)_"; thread_ts, channel_id)
            end
        catch; end
    end
end

# --- Core loop ---

"""
    start_monitor(config::SlackClawConfig) -> MonitorState

Authenticate with Slack, load persisted state, resolve listen-channel names,
and post the startup banner. Returns the [`MonitorState`](@ref) without
entering a message loop — use [`run_monitor`](@ref) for the blocking
entry point, or run `socket_loop!` yourself and call
[`stop_monitor!`](@ref) when done.
"""
function start_monitor(config::SlackClawConfig)
    @info "SlackClaw: authenticating with Slack..."
    config.bot_user_id = slack_auth_test(config)
    @info "SlackClaw: bot user ID = $(config.bot_user_id)"

    threads, persisted_ts, scheduled, listen_last_ts, last_proactive, pending, archived = load_state(config)
    last_ts = isempty(persisted_ts) ? slack_ts_now() : persisted_ts

    # No run is going yet: any status file of this channel's threads is left over
    sweep_status_files(config)

    # Resolve channel names for listen channels
    channel_names = Dict{String,String}()
    for ch_id in config.listen_channel_ids
        try
            info = slack_conversations_info(config, ch_id)
            channel_names[ch_id] = get(info, "name", ch_id)
            @info "SlackClaw: listen channel $(ch_id) → #$(channel_names[ch_id])"
        catch e
            @warn "SlackClaw: could not resolve channel name" channel_id=ch_id exception=e
            channel_names[ch_id] = ch_id
        end
        # Initialize last_ts for new listen channels
        if !haskey(listen_last_ts, ch_id)
            listen_last_ts[ch_id] = last_ts
        end
    end

    state = MonitorState(config, last_ts, true, Task[], nothing, threads,
                         Dict{String,Float64}(), scheduled, listen_last_ts,
                         channel_names, last_proactive, ReentrantLock(),
                         pending, archived)
    isempty(pending) || @info "SlackClaw: $(length(pending)) waiting message(s) from before the restart"

    if config.announce_startup
        info_parts = ["Repo: `$(config.repo_dir)`"]
        !isempty(config.model) && push!(info_parts, "Model: `$(config.model)`")
        config.agent_directives && push!(info_parts, "Agent mode")
        !isempty(config.listen_channel_ids) && push!(info_parts,
            "Listening: $(join(["#$(get(channel_names, c, c))" for c in config.listen_channel_ids], ", "))")
        config.proactive_enabled && push!(info_parts,
            "Proactive: every $(div(config.proactive_interval_s, 60))m")
        slack_post_message(config,
            "_SlackClaw monitor started_ — watching this channel. " * join(info_parts, " | "))
    end

    @info "SlackClaw: Socket Mode (reconcile every $(config.reconcile_interval_s)s)"
    return state
end

"""
    run_monitor(config::SlackClawConfig)

Blocking entry point for a single channel. Connects via Slack Socket Mode and
serves pushed message events until interrupted (Ctrl-C). Requires
`config.app_token` (an `xapp-` app-level token with `connections:write`) and
errors at startup if it is empty. To serve many channels of one workspace over
a single socket, use [`run_socket_fleet`](@ref). Fatal errors are appended to
`.slackclaw_crash.log` in `repo_dir` before rethrowing.
"""
function run_monitor(config::SlackClawConfig)
    crash_log = joinpath(config.repo_dir, ".slackclaw_crash.log")
    try
        isempty(config.app_token) &&
            error("app_token is empty — set SLACK_APP_TOKEN (xapp- token with " *
                  "connections:write scope). Run SlackClaw.setup() to provision it.")
        state = start_monitor(config)
        try
            socket_loop!(state)
        catch e
            e isa InterruptException || rethrow()
        finally
            stop_monitor!(state)
        end
    catch e
        open(crash_log, "a") do io
            println(io, "\n=== CRASH $(Dates.now()) ===")
            showerror(io, e, catch_backtrace())
            println(io)
        end
        @error "SlackClaw crashed — see $crash_log"
        rethrow()
    end
end

"""
Gap-fill reconciliation: fetch and dispatch anything newer than the cursors —
primary-channel history, tracked thread replies, and listen channels. Socket
Mode delivery is at-least-once with gaps across reconnects, so this runs on
every (re)connect and every `reconcile_interval_s`; the `claim_*!` cursor gates
drop anything the live socket already dispatched.
"""
function reconcile_messages!(state::MonitorState)
    state.running || return
    filter!(!istaskdone, state.active_tasks)

    n_threads = length(state.threads)
    n_sched = length(state.scheduled)
    @info "SlackClaw: polling (since $(state.last_ts), tasks=$(length(state.active_tasks)), threads=$n_threads, scheduled=$n_sched)"

    # 1. Top-level messages
    raw_msgs = slack_get_history(state.config, state.last_ts)
    @info "SlackClaw: got $(length(raw_msgs)) new channel message(s)"

    if !isempty(raw_msgs)
        parsed = parse_slack_messages(raw_msgs)
        for (msg, raw) in zip(parsed, raw_msgs)
            claim_primary!(state, msg.ts) || continue
            should_process(msg, state.config, raw) || continue
            dispatch_command!(state, msg)
        end
        save_state!(state)
    end

    # 2. Thread replies
    poll_threads!(state)

    # 3. Listen channels (respond in primary channel)
    poll_listen_channels!(state)
end

# --- Listen channel polling ---

"""Poll listen-only channels for new messages, dispatching responses to the primary channel."""
function poll_listen_channels!(state::MonitorState)
    config = state.config
    isempty(config.listen_channel_ids) && return

    for ch_id in config.listen_channel_ids
        state.running || break
        ch_last_ts = get(state.listen_last_ts, ch_id, state.last_ts)
        try
            raw_msgs = slack_get_history(config, ch_last_ts; channel_id=ch_id)
            isempty(raw_msgs) && continue

            ch_name = get(state.channel_names, ch_id, ch_id)
            parsed = parse_slack_messages(raw_msgs)
            for (msg, raw) in zip(parsed, raw_msgs)
                claim_listen!(state, ch_id, msg.ts) || continue
                should_process(msg, config, raw) || continue
                # Prefix message with sender + channel origin for Claude context
                prefixed_msg = listen_attributed_message(msg, ch_name)
                # Dispatch to primary channel (no reaction on listen channel -- we're read-only)
                dispatch_listen_command!(state, prefixed_msg, ch_name)
            end
            save_state!(state)
        catch e
            @error "SlackClaw listen channel poll error" channel_id=ch_id exception=(e, catch_backtrace())
        end
        sleep(0.5)  # stagger polls to avoid rate limits
    end
end

const LISTEN_RELEVANCE_PREFIX = """You are monitoring a shared Slack channel for messages relevant to your repo/role. \
If the following message is NOT relevant to your project, respond with exactly "$(SKIP_TOKEN)" and nothing else. \
If it IS relevant, respond normally.\n\n"""

"""Dispatch a message from a listen channel -- only post to primary channel if Claude deems it relevant."""
function dispatch_listen_command!(state::MonitorState, msg::SlackMessage, ch_name::String)
    config = state.config
    filter!(!istaskdone, state.active_tasks)

    if length(state.active_tasks) >= config.max_concurrent_tasks
        @info "SlackClaw: skipping listen channel message (busy)" channel=ch_name
        return
    end

    primary = config.slack_channel_id

    # Run Claude first to check relevance before posting anything
    task = @async begin
        try
            relevance_prompt = LISTEN_RELEVANCE_PREFIX * msg.text
            result = run_claude(relevance_prompt, config)

            # Skip if Claude says not relevant, errored, or empty
            response_text = strip(result.result_text)
            if !result.success || isempty(response_text) || is_decline(response_text)
                @info "SlackClaw: listen message skipped (not relevant)" channel=ch_name
                return
            end

            # Relevant — post header + response as a new thread in primary channel
            header = "_Message from #$(ch_name):_\n> $(msg.text)"
            thread_ts = slack_post_message(config, header; channel_id=primary)
            post_response(config, response_text, thread_ts; channel_id=primary)

            # Track the thread for follow-up replies
            if !isempty(result.session_id)
                track_thread!(state, thread_ts, primary; session_id=result.session_id)
            end
        catch e
            @error "SlackClaw listen dispatch error" channel=ch_name exception=(e, catch_backtrace())
        end
    end

    push!(state.active_tasks, task)
    return nothing
end

# --- Thread polling ---

function poll_threads!(state::MonitorState)
    # A snapshot: agent-loop tasks add threads while this loop waits on Slack
    for (thread_ts, session) in collect(state.threads)
        state.running || break
        try
            raw_replies = slack_get_replies(state.config, thread_ts, session.last_reply_ts;
                                           channel_id=session.channel_id)
            isempty(raw_replies) && continue
            parsed = parse_slack_messages(raw_replies)
            for (msg, raw) in zip(parsed, raw_replies)
                # Fails once the thread expired or was re-tracked (during the
                # call, or while an earlier reply here dispatched): the next poll
                # reads the rest against the live cursor
                claim_thread_reply!(state, session, msg.ts) || continue
                should_process(msg, state.config, raw) || continue
                dispatch_thread_reply!(state, msg, session)
            end
        catch e
            @error "SlackClaw thread poll error" thread_ts exception=(e, catch_backtrace())
        end
    end
    save_state!(state)
    expire_threads!(state)
end

"""Last-activity time for a thread session: newest reply seen, or creation time."""
function thread_last_active(s::ThreadSession)
    t = tryparse(Float64, s.last_reply_ts)
    return t === nothing ? s.created : max(s.created, t)
end

"""Sessions idle longer than `idle_cutoff_s` as of `now` (none when cutoff is 0)."""
function idle_expired_threads(threads::Dict{String,ThreadSession}, idle_cutoff_s::Int, now::Float64)
    idle_cutoff_s > 0 || return ThreadSession[]
    return [s for s in values(threads) if now - thread_last_active(s) > idle_cutoff_s]
end

"""
Drop threads idle beyond `max_thread_idle_s`, then enforce the
`max_active_threads` count cap (oldest first). Every tracked thread costs a
`conversations.replies` call per poll/reconcile cycle, so unbounded idle
threads become permanent rate-limit pressure. Expiry is SILENT — no notice is
posted (a bookkeeping announcement only pulls readers back into a dead
thread). A later user reply in an expired thread re-tracks it via the
`:thread_revive` route (fresh Claude session, same Slack thread), so expiry
costs the user nothing but the dropped conversation context.

A thread with work still to come (a run in flight, or a scheduled follow-up
pending) is never expired: the run's end, or the follow-up, would track it again
with a fresh cursor and lose the reply cursor it had.
"""
function expire_threads!(state::MonitorState)
    dropped = 0
    # A waiting message (queue_busy) is work to come too
    pending = union(Set(s.thread_ts for s in state.scheduled), Set(p.thread_ts for p in state.pending))
    evictable(s) = !haskey(state.busy_threads, s.thread_ts) && !(s.thread_ts in pending)
    # keep_expired_sessions: the session id outlives the tracking, so a later
    # reply in the thread resumes it (claim_thread_revive!)
    function drop!(s)
        delete!(state.threads, s.thread_ts)
        state.config.keep_expired_sessions && !isempty(s.session_id) &&
            (state.archived[s.thread_ts] = s.session_id)
        dropped += 1
    end

    for s in idle_expired_threads(state.threads, state.config.max_thread_idle_s, time())
        evictable(s) || continue
        drop!(s)
    end

    # The cap counts evictable threads only: threads kept for work to come sit
    # beside it, so they never push out a recent conversation
    cap = state.config.max_active_threads
    sorted = sort(filter(evictable, collect(values(state.threads))); by=s -> s.created)
    for s in first(sorted, Base.max(length(sorted) - cap, 0))
        drop!(s)
    end
    # Slack timestamps sort as times: the oldest threads' sessions go first
    excess = length(state.archived) - MAX_ARCHIVED_SESSIONS
    if excess > 0
        for th in first(sort(collect(keys(state.archived)); by=ts -> parse(Float64, ts)), excess)
            delete!(state.archived, th)
        end
    end

    dropped == 0 && return
    @info "SlackClaw: expired $dropped thread(s)"
    save_state!(state)
end

# --- Scheduled tasks ---

function check_scheduled!(state::MonitorState)
    now = time()
    filter!(!istaskdone, state.active_tasks)
    fired = ScheduledTask[]
    waiting = false
    # No yield in this loop: each due follow-up stays in `state.scheduled` (so
    # its thread cannot expire) until its run has the thread and a slot, and
    # nothing else can take either between the check and the start.
    for sched in filter(s -> s.due_at <= now, state.scheduled)
        # A follow-up whose thread is running, or with no free slot, waits until
        # both are free: two runs in one thread would write the same session.
        # It also waits behind the thread's waiting messages (queue_busy), which
        # may change or cancel it. It is marked deferred, so a restart (which
        # drops follow-ups whose time passed while the monitor was down) keeps it.
        if haskey(state.busy_threads, sched.thread_ts) ||
           length(state.active_tasks) >= state.config.max_concurrent_tasks ||
           any(p -> p.thread_ts == sched.thread_ts, state.pending)
            sched.deferred = true
            waiting = true
            continue
        end
        tracked = get(state.threads, sched.thread_ts, nothing)
        ch = tracked === nothing ? state.config.slack_channel_id : tracked.channel_id
        # Resume the thread's current session: the saved id can be older (the
        # thread moved to a fresh session after the follow-up was scheduled).
        # The saved id is used only when the thread is no longer tracked.
        sid = tracked === nothing ? sched.session_id : tracked.session_id
        # A follow-up resuming a session other than the one that scheduled it
        # (the thread started over: a refused resume, a late message run fresh
        # by an older version) is told so, decided here when it fires, so a
        # restart in between cannot lose it
        prompt = if isempty(sid)
            REVIVED_THREAD_NOTE * "\n" * sched.prompt
        elseif !isempty(sched.session_id) && sched.session_id != sid
            FOLLOWUP_OTHER_SESSION_NOTE * "\n" * sched.prompt
        else
            sched.prompt
        end
        # The notice is posted inside the run, before Claude starts; its Slack ts
        # is the cursor if the thread has to be tracked again
        started = run_agent_loop!(state, sched.thread_ts, prompt, sid; channel_id=ch,
            before_run = () -> slack_post_message(state.config, "_Scheduled follow-up firing..._";
                                                  thread_ts=sched.thread_ts, channel_id=ch))
        started || continue
        filter!(s -> s !== sched, state.scheduled)
        push!(fired, sched)
    end
    # Saved on every poll while a follow-up waits, not only the first: a save
    # that failed once must not leave the deferral unsaved
    (waiting || !isempty(fired)) || return
    try
        save_state!(state)
    catch e
        @error "SlackClaw: state save failed" exception=(e, catch_backtrace())
    end
    for sched in fired
        @info "SlackClaw: fired scheduled task for thread $(sched.thread_ts)"
    end
end

# --- Proactive mode ---

const PROACTIVE_LOG_FILE = ".slackclaw_proactive_log"
const PROACTIVE_TASKS_FILE = ".slackclaw_proactive_tasks"

const PROACTIVE_PREFIX = """You are running a proactive check. \
If nothing is worth posting, respond with exactly "$(SKIP_TOKEN)" and nothing else. \
Only post if you have something genuinely useful or interesting.

Read the proactive tasks file at "%TASKS_PATH%" for your current task suggestions. \
Read the proactive log file at "%LOG_PATH%" to see what you have posted recently. \
Do not repeat or re-report things already in the log. \
If you do post something, keep it concise.

"""

"""
    append_proactive_log(log_path, text; suppressed=false)

Append one flattened line to the proactive log. Posted entries are truncated to
a one-liner; suppressed entries keep the FULL text — the next cycle's dedup
reads this log, and a suppressed run's reasoning is its only trace
(suppressed != lost). Errors are swallowed: the log is best-effort and must
never take down the proactive task.
"""
function append_proactive_log(log_path::String, text::AbstractString; suppressed::Bool=false)
    try
        ts_str = Dates.format(Dates.now(), "yyyy-mm-dd HH:MM")
        entry = replace(suppressed ? text : first(text, 200), '\n' => ' ')
        tag = suppressed ? " [suppressed]" : ""
        open(log_path, "a") do io
            println(io, "[$ts_str]$tag $entry")
        end
    catch; end
end

"""Check if a proactive run is due, and if so, run Claude with the proactive prompt."""
function check_proactive!(state::MonitorState)
    config = state.config
    config.proactive_enabled || return
    tasks_path = joinpath(config.repo_dir, PROACTIVE_TASKS_FILE)
    isempty(config.proactive_prompt) && !isfile(tasks_path) && return

    now = time()
    elapsed = now - state.last_proactive
    elapsed >= config.proactive_interval_s || return

    filter!(!istaskdone, state.active_tasks)
    if length(state.active_tasks) >= config.max_concurrent_tasks
        @info "SlackClaw: skipping proactive check (busy)"
        return
    end

    state.last_proactive = now
    save_state!(state)

    primary = config.slack_channel_id
    log_path = joinpath(config.repo_dir, PROACTIVE_LOG_FILE)

    task = @async begin
        try
            prefix = replace(replace(PROACTIVE_PREFIX,
                "%LOG_PATH%" => log_path),
                "%TASKS_PATH%" => tasks_path)
            prompt = prefix
            !isempty(config.proactive_prompt) && (prompt *= config.proactive_prompt)
            result = run_claude(prompt, config)

            response_text = strip(result.result_text)
            if !result.success || isempty(response_text)
                @info "SlackClaw: proactive check — nothing to report"
                return
            end
            if is_decline(response_text)
                # Narrated decline: suppress the post, but preserve any
                # reasoning around the token for the next cycle's dedup
                response_text != SKIP_TOKEN &&
                    append_proactive_log(log_path, response_text; suppressed=true)
                @info "SlackClaw: proactive check — declined ($(SKIP_TOKEN))"
                return
            end

            # Post as new top-level message in primary channel
            thread_ts = slack_post_message(config, response_text; channel_id=primary)

            append_proactive_log(log_path, response_text)

            # Track thread for follow-up replies
            if !isempty(result.session_id)
                track_thread!(state, thread_ts, primary; session_id=result.session_id)
            end

            @info "SlackClaw: proactive check posted to channel"
        catch e
            @error "SlackClaw proactive check error" exception=(e, catch_backtrace())
        end
    end

    push!(state.active_tasks, task)
    return nothing
end

# --- Agent loop: the core dispatch with CONTINUE/SCHEDULE support ---

"""
    track_thread!(state, thread_ts, channel_id; session_id="", attempted="", session_missing=false,
                  cursor=thread_ts) -> String

Record a finished run in `thread_ts` and save state; returns the session id the
thread now holds (empty: nothing to resume, so the next reply starts a fresh
session with [`REVIVED_THREAD_NOTE`](@ref) in its prompt).

- `session_id` non-empty (the run printed one): the thread holds it.
- Otherwise (a failed run with no id): a tracked thread keeps the id it holds,
  which may be newer than the one this run `attempted` to resume (a scheduled
  task fires with the id it was saved with); an untracked thread starts with
  `attempted`. With `session_missing` (the CLI refused to resume `attempted`) that
  id is dropped, but only where the thread still holds it.

A tracked thread's `ThreadSession` is updated in place under `dispatch_lock`, never
replaced: a poll or socket claim holding the object keeps claiming against the
live cursor, and a tracked thread keeps the last reply it claimed, so a reply
posted while the run was finishing is still read. An untracked thread starts at
`cursor`, always a Slack timestamp: its parent `thread_ts` for a thread that is
new (a just-posted message, so no reply in it has been read), or the message a
run answered. The host clock is never used. With `cursor = ""` (the caller knows
no such boundary) an untracked thread is not tracked at all: reading it from a
guessed point could run handled replies again or skip unread ones.
A failed state save is logged, never thrown: it must not replace the run's reply.
"""
function track_thread!(state::MonitorState, thread_ts::AbstractString, channel_id::AbstractString;
                       session_id::AbstractString="", attempted::AbstractString="",
                       session_missing::Bool=false, cursor::AbstractString=thread_ts)
    held = lock(state.dispatch_lock) do
        s = get(state.threads, thread_ts, nothing)
        if s === nothing
            sid = !isempty(session_id) ? session_id : session_missing ? "" : attempted
            isempty(cursor) && return (String(sid), false)
            state.threads[thread_ts] = ThreadSession(
                String(thread_ts), String(sid), String(cursor), time(), String(channel_id))
            return (String(sid), true)
        end
        if !isempty(session_id)
            s.session_id = String(session_id)
        elseif session_missing && s.session_id == attempted
            s.session_id = ""
        end
        s.created = time()  # recent activity: the thread is not the oldest for the cap
        return (s.session_id, true)
    end
    sid, changed = held
    changed || return sid
    try
        save_state!(state)
    catch e
        @error "SlackClaw: state save failed" thread_ts exception=(e, catch_backtrace())
    end
    return sid
end

"""Line ending a failed run's reply when the session the thread resumes holds the failed run's work."""
const FAILED_RUN_CONTINUE_LINE = "_Reply in this thread to continue; the next run resumes this one._"

"""Line ending a failed run's reply when the failed run's work is in no session the thread resumes."""
const FAILED_RUN_RETRY_LINE = "_Reply in this thread to try again, saying what is still to be done: this run left nothing to resume, though some of its work may have run._"

"""
    failure_reply(reason, session_id) -> String

Thread text for a failed run: the reason, then a line saying that a reply in the
thread starts the next run. `session_id` is the session the thread resumes when
it holds the run's work (a run in this loop printed it, or a resumed run timed
out in it: the CLI writes its transcript as it goes and keeps the id across
`--resume`); then the line says the run continues. Pass "" otherwise (a start-up
failure, a fresh run that timed out): the work is in no session the thread can
resume, so the line asks what is still to be done. A long
reason (an error result's whole text) is cut to 3000 characters, so the line is
never lost to the post's chunk limit.
"""
function failure_reply(reason::AbstractString, session_id::AbstractString)
    reason = length(reason) > 3000 ? first(reason, 3000) * " …" : reason
    return string(reason, "\n\n", isempty(session_id) ? FAILED_RUN_RETRY_LINE : FAILED_RUN_CONTINUE_LINE)
end

"""Tell a message in a busy thread that the thread's run is still going (and
for how long); the message itself starts no run."""
function post_still_working(state::MonitorState, thread_ts::AbstractString,
                            channel_id::AbstractString)
    elapsed = round(Int, time() - get(state.busy_threads, thread_ts, time()))
    mins, secs = divrem(elapsed, 60)
    elapsed_str = mins > 0 ? "$(mins)m $(secs)s" : "$(secs)s"
    slack_post_message(state.config, "_Still working... ($(elapsed_str) elapsed)_";
                       thread_ts, channel_id)
end

"""Add a reaction, logging instead of throwing: on a failure path a lost reaction
must not cost the post that tells the user what happened."""
function react_quietly(config::SlackClawConfig, ts::AbstractString, emoji::AbstractString;
                       channel_id::AbstractString=config.slack_channel_id)
    isempty(ts) && return nothing
    try
        slack_add_reaction(config, ts, emoji; channel_id)
    catch e
        @error "SlackClaw: reaction failed" ts emoji exception=(e, catch_backtrace())
    end
    return nothing
end

"""Clear the thread's busy mark only if it is still `mark` (this run's): a run
that released it early must not clear the mark of a newer run in the thread."""
release_busy!(state::MonitorState, thread_ts::AbstractString, mark::Float64) =
    get(state.busy_threads, thread_ts, nothing) === mark && delete!(state.busy_threads, thread_ts)

"""
    run_agent_loop!(state, thread_ts, prompt, session_id; react_ts="", channel_id=state.config.slack_channel_id)

Run Claude in a loop, handling [CONTINUE] and [SCHEDULE] directives.
Posts each response to the thread. Watches status file during execution.
User-message callers pass `prompt` already sender-attributed
([`attribute_sender`](@ref)); scheduled/directive prompts are not user
messages and arrive bare. Returns `true` when the run started, `false` when it
was turned away: the thread already has a run (one run per thread, whatever
dispatched it: the message gets "Still working"), or every task slot is taken.

The check and the busy mark are one step with no yield in between.
`before_run` (the dispatcher's first Slack call: the 👀 reaction, the
follow-up notice) runs inside the task before Claude starts, so it is ordered
before anything the run posts, and its failure is logged, never fatal. When it
returns a Slack ts (a posted notice), that ts is the reply cursor should the run
have to track the thread again.

With `queue_busy` the dispatchers queue a user message that cannot run now
([`must_wait`](@ref)), so it is never turned away here, and
[`drain_pending!`](@ref) runs it later. `also_answers` are the ts of earlier
waiting messages this run answers together with `react_ts` (they get the same
reactions). The run is told a file (`SLACKCLAW_HANDLED`,
[`run_handled_path`](@ref)) in which it may list the ts of waiting messages its
reply answers. Those leave the queue once that reply is posted, while the run
still holds its thread. When the run fails, or its reply cannot be posted, the
list is discarded and they keep waiting.
"""
function run_agent_loop!(state::MonitorState, thread_ts::String, prompt::String,
                         session_id::String; react_ts::String="",
                         channel_id::String=state.config.slack_channel_id,
                         before_run=nothing,
                         also_answers::Vector{String}=String[])
    config = state.config
    filter!(!istaskdone, state.active_tasks)

    if haskey(state.busy_threads, thread_ts)
        post_still_working(state, thread_ts, channel_id)
        return false
    end
    if length(state.active_tasks) >= config.max_concurrent_tasks
        slack_post_message(config, "Busy — reply in this thread with the request to try again."; thread_ts, channel_id)
        return false
    end

    busy_mark = time()
    state.busy_threads[thread_ts] = busy_mark

    task = @async begin
        current_prompt = prompt
        current_session = session_id
        continue_count = 0
        reran_missing = false
        # The latest session a run in this loop named (printed, or a timed-out
        # resume): a failure reply promises "continue" only when the thread
        # resumes that session, which then holds the run's work
        printed_session = ""
        # A thread this run has to track (it was untracked) starts after the
        # message being answered, else after the run's own notice (set below):
        # both Slack timestamps. With neither, the run does not track it.
        new_cursor = react_ts

        # This run's own status file and, with queue_busy, its handled file (no
        # other run shares them), named inside the try below, so an error naming
        # them cannot skip the busy mark's release; "" means none. A cleanup
        # error is logged.
        status_path = ""
        handled_path = ""
        function clear_run_files!()
            for p in (status_path, handled_path)
                try
                    !isempty(p) && isfile(p) && rm(p; force=true)
                catch e
                    @error "SlackClaw: run file cleanup failed" thread_ts path=p exception=(e, catch_backtrace())
                end
            end
        end

        # Ends this run's hold on the thread once: releases the busy mark, then
        # clears the run's files. A failed run calls it before posting its
        # reason, so a reply meanwhile can start a run that this run no longer
        # touches. A handled file still there lists messages whose answer was
        # never posted: it goes unread, and they keep waiting.
        released = false
        function finish_run!()
            released && return
            released = true
            release_busy!(state, thread_ts, busy_mark)
            clear_run_files!()
        end
        # The run's reactions go on every message it answers
        react_answered(emoji) = foreach(ts -> react_quietly(config, ts, emoji; channel_id),
                                        [react_ts; also_answers])

        try
            # Inside the try: nothing after the busy mark can skip its release.
            # Files left by an earlier run in this thread (the monitor stopped
            # mid-run) are not this run's progress, nor its answers.
            status_path = run_status_path(config, channel_id, thread_ts)
            config.queue_busy && (handled_path = run_handled_path(config, channel_id, thread_ts))
            clear_run_files!()
            if before_run !== nothing
                try
                    r = before_run()
                    isempty(new_cursor) && r isa AbstractString && (new_cursor = String(r))
                catch e
                    @error "SlackClaw: dispatch notice failed" thread_ts exception=(e, catch_backtrace())
                end
            end
            while true
                # Start status file watcher
                stop_watcher = Ref(false)
                watcher = @async watch_status_file(config, thread_ts, stop_watcher;
                                                   channel_id, path=status_path)

                # Run Claude (pass thread context for file upload support, and
                # the run's status file)
                result = try
                    run_claude(current_prompt, config;
                        session_id=current_session,
                        thread_ts=thread_ts,
                        channel_id=channel_id,
                        status_path=status_path,
                        handled_path=handled_path)
                finally
                    stop_watcher[] = true
                end

                # The CLI has no such session (its transcripts moved or were
                # removed): drop the id and run this message again at once, so a
                # stale id never costs the user a reply. The rerun resumes the
                # thread's own session when it holds a different one (a scheduled
                # task fires with the id it was saved with), else starts fresh
                # with REVIVED_THREAD_NOTE. Once per dispatched message, its
                # [CONTINUE] steps included.
                isempty(result.session_id) || (printed_session = result.session_id)
                if result.session_missing && !reran_missing
                    reran_missing = true
                    held = track_thread!(state, thread_ts, channel_id;
                        attempted=current_session, session_missing=true, cursor=new_cursor)
                    @info "SlackClaw: session not found, running again" thread_ts refused=current_session resume=held
                    isempty(held) && (current_prompt = REVIVED_THREAD_NOTE * "\n" * current_prompt)
                    current_session = held
                    continue
                end

                # Update session tracking after every run. A failed run keeps its
                # thread tracked even with no session id (a timeout, or a failure
                # that printed none): the reconcile poll then reads replies in the
                # thread, so a reply starts a new run with or without a socket
                # event. A session the CLI refused to resume is dropped.
                current_session = track_thread!(state, thread_ts, channel_id;
                    session_id=result.session_id, attempted=current_session,
                    session_missing=result.session_missing, cursor=new_cursor)

                if !result.success
                    # The reply invites an immediate answer, so the run lets go
                    # of the thread before it is posted: a reply that arrives
                    # while the post is in flight starts a run instead of "Still
                    # working". A failed reaction must not cost the post, and a
                    # failed post is only logged: the run's bookkeeping is done,
                    # and a newer run may own the thread by then.
                    react_answered("x")
                    finish_run!()
                    try
                        post_response(config, failure_reply(result.result_text,
                                          current_session == printed_session ? current_session : ""),
                                      thread_ts; channel_id)
                    catch e
                        @error "SlackClaw: failure reply not posted" thread_ts exception=(e, catch_backtrace())
                    end
                    break
                end

                # Parse directives
                directive, clean_text = if config.agent_directives
                    parse_directives(result.result_text)
                else
                    (DIRECTIVE_DONE, result.result_text)
                end

                # Post the clean response (directive-only messages leave clean_text empty).
                # The skip gate sits here, AFTER the session bookkeeping above — a skipped
                # message must still update thread state so later replies keep continuity.
                skipped = should_skip_response(clean_text, config.allow_skip)
                replied = true
                if skipped
                    @info "SlackClaw: primary message skipped by $(SKIP_TOKEN)" thread_ts channel_id
                    # Eyes-as-intent: take back the dispatch-time "seen" mark —
                    # lingering eyes would promise a reply that never comes;
                    # their removal signals "saw it, deliberately staying out"
                    foreach(ts -> slack_reactions_remove(config, ts, "eyes"; channel_id), filter(!isempty, [react_ts; also_answers]))
                elseif !isempty(strip(clean_text))
                    post_response(config, clean_text, thread_ts; channel_id)
                elseif directive.type == :done
                    # Claude did work (tool use) but produced no text response
                    post_response(config, "_Done — changes applied._", thread_ts; channel_id)
                else
                    replied = false  # a bare [CONTINUE]/[SCHEDULE]: nothing said yet
                end

                # queue_busy: the waiting messages this reply answered leave the
                # queue now that it is posted, never before: a run that fails, or
                # a post that does, leaves them waiting. They are marked like the
                # message the run was for.
                if replied
                    for ts in take_handled!(state, handled_path)
                        if skipped
                            slack_reactions_remove(config, ts, "eyes"; channel_id)
                        else
                            react_quietly(config, ts, "white_check_mark"; channel_id)
                        end
                    end
                end

                if directive.type == :continue
                    continue_count += 1
                    if continue_count >= config.max_continue
                        slack_post_message(config,
                            "_Reached max continue limit ($(config.max_continue)). Stopping._";
                            thread_ts, channel_id)
                        break
                    end
                    @info "SlackClaw: [CONTINUE] #$continue_count in thread $thread_ts"
                    current_prompt = directive.prompt
                    # Loop continues immediately

                elseif directive.type == :schedule
                    due = time() + directive.delay_s
                    push!(state.scheduled, ScheduledTask(
                        thread_ts, current_session, directive.prompt, due))
                    # The follow-up is queued: a failed save or confirmation is
                    # logged, never an error reply inviting a retry (which would
                    # queue it twice)
                    try
                        save_state!(state)
                    catch e
                        @error "SlackClaw: follow-up queued, but saving it failed" thread_ts exception=(e, catch_backtrace())
                    end
                    try
                        mins = round(Int, directive.delay_s / 60)
                        slack_post_message(config,
                            "_Scheduled follow-up in $(mins)m._";
                            thread_ts, channel_id)
                    catch e
                        @error "SlackClaw: follow-up queued, but its notice failed" thread_ts exception=(e, catch_backtrace())
                    end
                    @info "SlackClaw: [SCHEDULE] $(directive.delay_s)s for thread $thread_ts"
                    break

                else  # :done
                    # No checkmark on a deliberately skipped message — it would itself be noise
                    # Best effort: the answer is posted, so a failed reaction
                    # must not turn into an error reply inviting a retry
                    !skipped && react_answered("white_check_mark")
                    break
                end
            end
        catch e
            @error "SlackClaw agent loop error" exception=(e, catch_backtrace())
            # Once the run has let go of the thread it records nothing more
            if !released
                try
                    # Same as a failed run: the thread stays reachable by a reply
                    current_session = track_thread!(state, thread_ts, channel_id;
                                                    attempted=current_session, cursor=new_cursor)
                    err_msg = e isa Exception ? string(typeof(e).name.name) : "Unknown error"
                    react_answered("x")
                    finish_run!()
                    slack_post_message(config,
                        failure_reply("Error: $err_msg (check server logs)",
                                      current_session == printed_session ? current_session : "");
                        thread_ts, channel_id)
                catch e2
                    @error "SlackClaw: error reply not posted" thread_ts exception=(e2, catch_backtrace())
                end
            end
        finally
            finish_run!()
            if config.queue_busy
                # Once this task is done (its slot free), the next waiting message
                # can run at once rather than at the next housekeeping tick
                me = current_task()
                @async try
                    wait(me)
                catch
                finally
                    try
                        drain_pending!(state)
                    catch e
                        @error "SlackClaw: running waiting messages failed" exception=(e, catch_backtrace())
                    end
                end
            end
        end
    end

    push!(state.active_tasks, task)
    return true
end

# --- Dispatch: top-level messages ---

function dispatch_command!(state::MonitorState, msg::SlackMessage;
                          channel_id::String=state.config.slack_channel_id)
    config = state.config

    # Dynamic proactive frequency adjustment. Matched against the caption only:
    # a file named "proactive off.txt" must not toggle anything.
    caption = caption_of(msg.text)
    m = match(r"proactive\s+(?:every|interval)\s+(\d+[hm]\w*)"i, caption)
    if m !== nothing
        new_interval = parse_duration(String(m.captures[1]))
        config.proactive_interval_s = new_interval
        mins = div(new_interval, 60)
        slack_post_message(config, "_Proactive interval set to $(mins)m._";
            thread_ts=msg.ts, channel_id)
        return
    end
    m = match(r"proactive\s+(on|off)"i, caption)
    if m !== nothing
        config.proactive_enabled = lowercase(m.captures[1]) == "on"
        status = config.proactive_enabled ? "enabled" : "disabled"
        slack_post_message(config, "_Proactive mode $(status)._";
            thread_ts=msg.ts, channel_id)
        return
    end

    # queue_busy: a message that cannot run now waits for its turn (drain_pending!
    # adds the late-parent note then, if the thread has a session)
    if must_wait(state, msg.ts)
        enqueue_pending!(state, PendingMessage(msg.ts, msg.ts, attribute_sender(msg.text, msg.user), channel_id))
        return
    end

    filter!(!istaskdone, state.active_tasks)

    # The message's own thread already has a run: a reply in it arrived first
    # (this message reached us late, by reconciliation) and revived the thread.
    # One run per thread, so this one does not run, and says so plainly rather
    # than "Still working", which would read as if it were being handled.
    # Checked before the slot limit, so the user gets the resend instruction.
    if haskey(state.busy_threads, msg.ts)
        slack_post_message(config,
            "_This thread already has a run going, so this message was not run. " *
            "Reply in this thread with the request when it finishes._";
            thread_ts=msg.ts, channel_id)
        return
    end

    if length(state.active_tasks) >= config.max_concurrent_tasks
        slack_post_message(config,
            "Busy with $(length(state.active_tasks)) task(s) — please wait.";
            thread_ts=msg.ts, channel_id)
        return
    end

    # Eyes-as-intent: eyes go on at dispatch on ALL channels — on allow_skip
    # channels the skip branch of run_agent_loop! takes them back OFF when the
    # reply is [SKIP]. Lingering eyes = reply coming; vanished eyes = seen,
    # deliberately staying out. The reaction goes on inside the run, before
    # Claude starts. The run tracks the thread when it ends, whatever the
    # outcome, with its cursor at this message, so a reply posted during the run
    # is read afterwards by the reconcile poll.
    #
    # A message whose thread is already tracked reached us late (a reply in its
    # thread was delivered and ran first, e.g. under a `me_message` the socket
    # skips): it resumes the thread's session rather than starting one, so the
    # thread keeps one conversation (a follow-up the reply scheduled resumes it).
    # The prompt says replies were handled before it arrived and that it may
    # have been edited since, so on a conflict Claude asks which one stands.
    tracked = get(state.threads, msg.ts, nothing)
    sid = tracked === nothing ? "" : tracked.session_id
    prompt = (isempty(sid) ? "" : LATE_PARENT_NOTE * "\n") * attribute_sender(msg.text, msg.user)
    run_agent_loop!(state, msg.ts, prompt, sid;
                    react_ts=msg.ts, channel_id,
                    before_run = () -> slack_add_reaction(config, msg.ts, "eyes"; channel_id))
end

"""
Prepended to a scheduled follow-up's prompt when it fires in a session other
than the one that scheduled it (the thread started over since): that session
may not have what the follow-up refers to.
"""
const FOLLOWUP_OTHER_SESSION_NOTE = """
[note from the dispatcher: this is a follow-up scheduled earlier in this Slack thread, in a \
conversation that may not be this one. If it refers to something you do not have, say so \
and ask the user; do not guess.]"""

"""
Prepended to a top-level message that reaches the monitor after a reply in its
thread already ran, when it resumes that thread's session. The message was
posted first but may have been edited since (Slack keeps its ts), so the note
states no precedence: on a conflict with the replies Claude asks which stands.
"""
const LATE_PARENT_NOTE = """
[note from the dispatcher: the message below is this Slack thread's original top-level \
post. It reached the dispatcher late: replies in this thread were already handled before \
it arrived, and it may have been edited since it was first posted, so which instruction is \
newer is not known. If it conflicts with those replies, ask the user which one stands; do \
not guess. Who sent each message is given by that message's own [from] line.]"""

# --- Dispatch: thread replies ---

"""
Prepended to the prompt when dispatching into a thread with no Claude session to
resume (empty `session_id`): a revived expired thread, or a thread whose earlier
run failed without a session id. The Slack thread looks continuous to the user,
but the earlier context is gone. The note makes Claude disclose that only when
the message actually depends on the missing context — an unconditional "context
expired" reply would be the same bookkeeping noise the silent-expiry change
removed.
"""
const REVIVED_THREAD_NOTE = """
[note from the dispatcher: the earlier conversation in this Slack thread is NOT \
available to you. If the message relies on that earlier content, say the earlier \
context is not available and ask the user to restate what you need; do not guess. \
If the message stands on its own, just answer it and do not mention this.]"""

"""Prompt for a thread dispatch: sender-attributed text, with
[`REVIVED_THREAD_NOTE`](@ref) prepended when the session has no Claude context
to resume."""
thread_prompt(session::ThreadSession, msg::SlackMessage) =
    (isempty(session.session_id) ? REVIVED_THREAD_NOTE * "\n" : "") *
    attribute_sender(msg.text, msg.user)

function dispatch_thread_reply!(state::MonitorState, msg::SlackMessage, session::ThreadSession)
    config = state.config
    ch = session.channel_id

    # queue_busy: a reply that cannot run now waits for its turn
    if must_wait(state, session.thread_ts)
        enqueue_pending!(state, PendingMessage(session.thread_ts, msg.ts, attribute_sender(msg.text, msg.user), ch))
        return
    end

    # Same eyes-as-intent contract as dispatch_command! — a [SKIP]ped thread
    # reply gets its eyes removed in the agent loop's skip branch. The reaction
    # goes on inside the run, before Claude starts. A busy thread gets "Still
    # working" from run_agent_loop! (one run per thread).
    run_agent_loop!(state, session.thread_ts, thread_prompt(session, msg),
                    session.session_id; react_ts=msg.ts, channel_id=ch,
                    before_run = () -> slack_add_reaction(config, msg.ts, "eyes"; channel_id=ch))
end

# --- Waiting messages (queue_busy) ---

"""
Prepended when several waiting messages of one sender run together.
"""
const QUEUED_MESSAGES_NOTE = """
[note from the dispatcher: the sender named below posted several messages in this Slack \
thread, and they waited for a run. They follow oldest first, with a line of three dashes \
between them. Answer them together, in one reply; the last one is the newest of them.]"""

"""
    must_wait(state, thread_ts) -> Bool

Whether a user message for `thread_ts` goes to the queue instead of starting a
run (`queue_busy`; always `false` without it): its thread has a run, every slot
is taken, or the monitor is stopping. Also when any message is waiting already,
even if this one could run: the queue then decides who is next, so a newer
message never starts before an older one (after a restart, after a failed run,
when a slot has just come free).
"""
function must_wait(state::MonitorState, thread_ts::AbstractString)
    state.config.queue_busy || return false
    filter!(!istaskdone, state.active_tasks)
    return !state.running || !isempty(state.pending) || haskey(state.busy_threads, thread_ts) ||
           length(state.active_tasks) >= state.config.max_concurrent_tasks
end

"""
    run_handled_path(config, channel_id, thread_ts) -> String

The file in which a run lists, one ts per line, the waiting messages its reply
answers (`queue_busy`): the run's status file name plus `.handled`. Given to
the child as `SLACKCLAW_HANDLED`.
"""
run_handled_path(config::SlackClawConfig, channel_id::AbstractString, thread_ts::AbstractString) =
    run_status_path(config, channel_id, thread_ts) * ".handled"

"""
    enqueue_pending!(state, p)

Put a user message in the queue (once: a redelivery of the same ts is not added
again), save the state, so a restart keeps it, and run whatever can run now
([`drain_pending!`](@ref)). The 👀 (seen, reply coming) goes on in a task of its
own: a caller going through several messages (the reconcile poll) must not wait
on Slack between them, where a newer message from the socket could move the
reply cursor past the ones it has yet to claim. A failed reaction or save is logged.
"""
function enqueue_pending!(state::MonitorState, p::PendingMessage)
    any(q -> q.ts == p.ts, state.pending) && return nothing
    push!(state.pending, p)
    waiting = length(state.pending)
    try
        save_state!(state)
    catch e
        @error "SlackClaw: state save failed" exception=(e, catch_backtrace())
    end
    @async begin
        @info "SlackClaw: message waits for its turn" thread_ts=p.thread_ts ts=p.ts waiting
        react_quietly(state.config, p.ts, "eyes"; channel_id=p.channel_id)
    end
    drain_pending!(state)
    return nothing
end

"""The ts a run's handled file names; none when there is no such file. A read error is logged."""
function handled_ts(path::AbstractString)
    try
        isfile(path) || return Set{String}()
        return Set{String}(filter!(!isempty, strip.(readlines(path))))
    catch e
        @error "SlackClaw: handled file unreadable" path exception=(e, catch_backtrace())
        return Set{String}()
    end
end

"""
    take_handled!(state, path) -> Vector{String}

Read a run's handled file (`path`, one ts per line), remove it, and take the
waiting messages it names out of the queue. Returns the ts of those that were
waiting. Called once the reply that answers them is posted. Never throws: an
error is logged, and the reply stands.
"""
function take_handled!(state::MonitorState, path::AbstractString)
    named = handled_ts(path)
    isempty(named) && return String[]
    try
        rm(path; force=true)
    catch e
        @error "SlackClaw: handled file not removed" path exception=(e, catch_backtrace())
    end
    taken = [p.ts for p in state.pending if p.ts in named]
    isempty(taken) && return taken
    filter!(p -> !(p.ts in named), state.pending)
    try
        save_state!(state)
    catch e
        @error "SlackClaw: state save failed" exception=(e, catch_backtrace())
    end
    @info "SlackClaw: run answered waiting message(s)" taken
    return taken
end

"""The session a thread's waiting messages resume: the one it is tracked with,
else the one kept at expiry, else none (`""`)."""
function waiting_session(state::MonitorState, thread_ts::AbstractString)
    tracked = get(state.threads, thread_ts, nothing)
    return tracked !== nothing ? tracked.session_id : get(state.archived, thread_ts, "")
end

"""The `[from …]` line a waiting message starts with ([`attribute_sender`](@ref) wrote it)."""
sender_line(p::PendingMessage) = String(first(split(p.prompt, '\n'; limit=2)))

"""
    next_batch(state, items) -> Vector{PendingMessage}

The waiting messages of one thread (`items`, oldest first) that run next,
together: the first one and those after it from the same sender. Only the first
`[from …]` line of a prompt is authoritative, so one prompt never carries two
people's messages; the next person's get the run after. A top-level message
whose thread has a session already runs alone, since [`LATE_PARENT_NOTE`](@ref)
describes that one message.
"""
function next_batch(state::MonitorState, items::Vector{PendingMessage})
    p1 = items[1]
    p1.ts == p1.thread_ts && !isempty(waiting_session(state, p1.thread_ts)) && return items[1:1]
    n = findfirst(p -> sender_line(p) != sender_line(p1), items)
    return n === nothing ? items : items[1:n-1]
end

"""
    pending_prompt(state, items) -> (prompt, session_id)

The prompt and session for running the waiting messages `items` together (one
thread, one sender, oldest first: [`next_batch`](@ref)), decided now from what
the thread holds ([`waiting_session`](@ref)). Several messages go under one
`[from …]` line, with [`QUEUED_MESSAGES_NOTE`](@ref). A thread with no session
gets [`REVIVED_THREAD_NOTE`](@ref) unless its own top-level message is among the
items (a new thread, nothing lost); a top-level message whose thread already has
a session (replies ran first) gets [`LATE_PARENT_NOTE`](@ref).
"""
function pending_prompt(state::MonitorState, items::Vector{PendingMessage})
    p1 = items[1]
    sid = waiting_session(state, p1.thread_ts)
    has_parent = any(p -> p.ts == p1.thread_ts, items)
    body = if length(items) == 1
        p1.prompt
    else
        from = sender_line(p1)
        texts = [lstrip(chopprefix(p.prompt, from), '\n') for p in items]
        QUEUED_MESSAGES_NOTE * "\n" * from * "\n\n" * join(texts, "\n\n---\n\n")
    end
    note = if isempty(sid)
        has_parent ? "" : REVIVED_THREAD_NOTE * "\n"
    else
        has_parent ? LATE_PARENT_NOTE * "\n" : ""
    end
    return note * body, sid
end

"""
    drain_pending!(state)

Run waiting messages whose thread is free, while slots last: per thread the
oldest ones, as [`next_batch`](@ref) groups them; the rest wait for that run to
end. Called when a message joins the queue, when a run ends, and by the
housekeeping loop. Does nothing once the monitor is stopping: the messages stay
in the saved queue for the next start. A thread with a message that a run still
going lists in its handled file is left until that run ends, which either
answers the message or leaves it waiting. No yield between a thread's check and
its run's start (run_agent_loop! sets the busy mark at once).
"""
function drain_pending!(state::MonitorState)
    (state.running && !isempty(state.pending)) || return nothing
    filter!(!istaskdone, state.active_tasks)
    listed = Set{String}()
    for th in keys(state.busy_threads)
        s = get(state.threads, th, nothing)
        ch = s === nothing ? state.config.slack_channel_id : s.channel_id
        union!(listed, handled_ts(run_handled_path(state.config, ch, th)))
    end
    started = false
    for th in unique(p.thread_ts for p in state.pending)
        length(state.active_tasks) >= state.config.max_concurrent_tasks && break
        haskey(state.busy_threads, th) && continue
        # By ts, not arrival: the reconcile poll can bring an older message late
        items = sort(filter(p -> p.thread_ts == th, state.pending); by=p -> p.ts)
        any(p -> p.ts in listed, items) && continue
        batch = next_batch(state, items)
        prompt, sid = pending_prompt(state, batch)
        sid == get(state.archived, th, nothing) && delete!(state.archived, th)
        last_item = batch[end]
        run_agent_loop!(state, th, prompt, sid; react_ts=last_item.ts,
                        channel_id=last_item.channel_id,
                        also_answers=[p.ts for p in batch[1:end-1]]) || continue
        filter!(p -> !(p in batch), state.pending)
        started = true
    end
    started || return nothing
    try
        save_state!(state)
    catch e
        @error "SlackClaw: state save failed" exception=(e, catch_backtrace())
    end
    return nothing
end

# --- Shutdown ---

"""
    stop_monitor!(state::MonitorState)

Stop the monitor: flips `state.running` (loops and background tasks exit at
their next check), waits for in-flight dispatch tasks, and posts a shutdown
notice to the primary channel. Waiting messages (`queue_busy`) are not started;
they stay in the saved state for the next start.
"""
function stop_monitor!(state::MonitorState)
    @info "SlackClaw: stopping monitor..."
    state.running = false
    for t in state.active_tasks
        try wait(t) catch; end
    end
    empty!(state.active_tasks)
    # Same gate as the startup banner: `run_monitor`'s `finally` reaches here on
    # crashes too, so an ungated notice spams the channel on every supervised
    # (systemd Restart=) crash-loop cycle exactly like the startup banner would.
    if state.config.announce_startup
        try
            slack_post_message(state.config, "_SlackClaw monitor stopped._")
        catch; end
    end
    @info "SlackClaw: stopped."
    return nothing
end
