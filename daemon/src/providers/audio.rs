use std::process::Command;

use serde_json::Value;

/// True iff `app` has an open, uncorked audio capture stream (a PipeWire /
/// PulseAudio source-output), matched exactly against the stream's
/// `application.process.binary` or `application.name`. Discord, for
/// example, opens one (`binary = "Discord"`) only while connected to a
/// voice channel, and closes it on leaving - verified on this machine.
///
/// Shells out to `pactl -f json list source-outputs` (works against both
/// pipewire-pulse and plain PulseAudio) rather than linking libpipewire /
/// libpulse for one list read. Wrapped in `timeout` so a wedged audio
/// server can't stall rule evaluation. Any failure - `pactl` missing, no
/// audio server, timeout, unparseable output - is `false`, the same safe
/// default every other provider uses.
pub fn capture_active(app: &str) -> bool {
    let Ok(output) = Command::new("timeout")
        .args(["2", "pactl", "-f", "json", "list", "source-outputs"])
        .output()
    else {
        return false;
    };
    if !output.status.success() {
        return false;
    }
    let Ok(streams) = serde_json::from_slice::<Value>(&output.stdout) else {
        return false;
    };
    has_capture(&streams, app)
}

/// Pure matching over `pactl`'s JSON, split out so it can be tested
/// without a live audio server.
fn has_capture(streams: &Value, app: &str) -> bool {
    let Some(streams) = streams.as_array() else {
        return false;
    };
    streams.iter().any(|s| {
        if s["corked"].as_bool() == Some(true) {
            return false;
        }
        let props = &s["properties"];
        props["application.process.binary"].as_str() == Some(app)
            || props["application.name"].as_str() == Some(app)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn stream(binary: &str, name: &str, corked: bool) -> Value {
        json!({
            "corked": corked,
            "properties": {
                "application.process.binary": binary,
                "application.name": name,
            }
        })
    }

    #[test]
    fn matches_open_uncorked_stream_by_binary_or_name() {
        // Shape taken from a real Discord voice session on this machine.
        let discord = stream("Discord", "WEBRTC VoiceEngine", false);

        assert!(has_capture(&json!([discord.clone()]), "Discord"));
        assert!(has_capture(&json!([discord.clone()]), "WEBRTC VoiceEngine"));
        assert!(has_capture(
            &json!([stream("obs", "OBS", false), discord.clone()]),
            "Discord"
        ));

        // Left voice: no streams at all.
        assert!(!has_capture(&json!([]), "Discord"));
        // Another app recording doesn't count.
        assert!(!has_capture(
            &json!([stream("obs", "OBS", false)]),
            "Discord"
        ));
        // Exact match only, not substring or case-insensitive.
        assert!(!has_capture(&json!([discord.clone()]), "Disc"));
        assert!(!has_capture(&json!([discord]), "discord"));
        // A corked (paused) stream isn't actively capturing.
        assert!(!has_capture(
            &json!([stream("Discord", "WEBRTC VoiceEngine", true)]),
            "Discord"
        ));
        // Garbage output.
        assert!(!has_capture(&json!({"not": "an array"}), "Discord"));
    }
}
