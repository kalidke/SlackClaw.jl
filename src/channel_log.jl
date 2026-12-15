"""
Channel log (`config.event_log`): one JSON line per message event the socket
delivers for the primary channel, so that every run can know what was said in
the other threads. SlackClaw only writes it; the channel's own tools read it.

A line is `{"kind", "ts", "thread_ts", "user", "bot_id", "subtype", "text",
"channel", "logged_at"}`:

- `"post"`: a new message, from anyone, the bot's own included. `text` is
  [`message_text`](@ref) (caption, then one line per attached file).
- `"edit"`: the message `ts` now reads `text`.
- `"delete"`: the message `ts` was deleted; a reader drops it.
- `"merge"`: the top-level message `ts` joined the thread `thread_ts` (a
  follow-up, `merge_followups_s`); a reader counts it in that thread. Written
  by the dispatcher, not from a Slack event.

`thread_ts` is `""` for a top-level message. The socket is the only writer, so
a message posted while the socket was down (between a disconnect and the
reconnect) is not in the log; the reconcile poll still dispatches it.
"""

# Message subtypes logged as posts: an ordinary message, a reply also sent to
# the channel, a file post, a bot or webhook post, a /me message.
const CHANNEL_LOG_POST_SUBTYPES = ("", "thread_broadcast", "file_share", "bot_message", "me_message")

"""
    channel_log_record(event) -> Union{Dict{String,Any},Nothing}

The channel-log line for one Socket Mode event, or `nothing` when the event is
not logged (not a message, a join or other notice, an edit that left the text
as it was: Slack sends `message_changed` for unfurls and reply counts too).
Pure; `logged_at` is added by [`append_channel_log`](@ref).
"""
function channel_log_record(event::AbstractDict)
    get(event, "type", "") == "message" || return nothing
    sub = get(event, "subtype", "")
    ch = get(event, "channel", "")
    rec(kind, m; text=message_text(m)) = Dict{String,Any}(
        "kind" => kind,
        "ts" => get(m, "ts", ""),
        "thread_ts" => get(m, "thread_ts", "") == get(m, "ts", "") ? "" : get(m, "thread_ts", ""),
        "user" => get(m, "user", ""),
        "bot_id" => get(m, "bot_id", ""),
        "subtype" => get(m, "subtype", ""),
        "text" => text,
        "channel" => ch)
    if sub == "message_changed"
        m = get(event, "message", nothing)
        m isa AbstractDict || return nothing
        prev = get(event, "previous_message", nothing)
        prev isa AbstractDict && message_text(prev) == message_text(m) && return nothing
        return rec("edit", m)
    elseif sub == "message_deleted"
        prev = get(event, "previous_message", nothing)
        m = prev isa AbstractDict ? prev : Dict{String,Any}()
        r = rec("delete", m; text="")
        r["ts"] = get(event, "deleted_ts", get(m, "ts", ""))
        return isempty(r["ts"]) ? nothing : r
    elseif sub in CHANNEL_LOG_POST_SUBTYPES
        isempty(get(event, "ts", "")) && return nothing
        return rec("post", event)
    end
    return nothing
end

"""
    append_channel_log_line(config, rec)

Append one record to the channel log (`config.event_log`), stamped `logged_at`;
nothing when the log is off. Also used for SlackClaw's own `"merge"` lines (a
top-level message that joined an earlier thread, `merge_followups_s`). A failed
write is logged, never thrown.
"""
function append_channel_log_line(config::SlackClawConfig, rec::AbstractDict)
    isempty(config.event_log) && return nothing
    rec["logged_at"] = time()
    try
        open(joinpath(config.repo_dir, config.event_log), "a") do io
            # One write per line, so a reader never sees half a record
            write(io, JSON.json(rec) * "\n")
        end
    catch e
        @error "SlackClaw: channel log write failed" exception=(e, catch_backtrace())
    end
    return nothing
end

"""
    append_channel_log(config, event)

Append the event's [`channel_log_record`](@ref) to `config.event_log` (in
`repo_dir`) when the log is on and the event is in the primary channel. A
failed write is logged, never thrown: the log must not cost a dispatch.
"""
function append_channel_log(config::SlackClawConfig, event::AbstractDict)
    isempty(config.event_log) && return nothing
    get(event, "channel", "") == config.slack_channel_id || return nothing
    r = channel_log_record(event)
    r === nothing && return nothing
    return append_channel_log_line(config, r)
end
