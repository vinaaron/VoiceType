"""
Sound and notification feedback. Pasting lives in VoiceCLIVisual.app.
"""

import subprocess
import os


def play_sound(sound_name: str = "Ping", blocking: bool = False) -> None:
    """
    Play a system sound for audio feedback.

    Args:
        sound_name: Name of the system sound (without extension).
                   Common options: "Ping", "Pop", "Tink", "Purr", "Funk"
        blocking: If False (default), play asynchronously and return immediately.
                  If True, wait for sound to finish before returning.
    """
    sound_path = f"/System/Library/Sounds/{sound_name}.aiff"

    if os.path.exists(sound_path):
        if blocking:
            subprocess.run(
                ["afplay", sound_path],
                check=False,
                capture_output=True
            )
        else:
            # Play asynchronously - don't block waiting for sound to finish
            subprocess.Popen(
                ["afplay", sound_path],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL
            )


_TERMINAL_NOTIFIER = "/opt/homebrew/bin/terminal-notifier"


def notify(title: str, message: str) -> None:
    """
    Show a macOS notification.

    Prefers terminal-notifier (clickable, dismissable, no AppleScript stall)
    when present; falls back to osascript display notification.
    """
    if os.path.exists(_TERMINAL_NOTIFIER):
        subprocess.Popen(
            [_TERMINAL_NOTIFIER, "-title", title, "-message", message, "-group", "voice-cli"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return

    script = f'display notification "{message}" with title "{title}"'
    result = subprocess.run(
        ["osascript", "-e", script],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        from logger import log_error
        log_error(f"notify osascript failed: {result.stderr.strip()}")
