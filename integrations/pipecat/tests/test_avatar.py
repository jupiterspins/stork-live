import asyncio

import pytest
from pipecat.frames.frames import TTSStartedFrame, TextFrame
from pipecat.processors.frame_processor import FrameDirection
from pipecat.processors.frameworks.rtvi.frames import RTVIServerMessageFrame

from pipecat_stork import MESSAGE_TYPE, StorkLiveAvatar


def test_avatar_values(monkeypatch):
    monkeypatch.delenv("STORK_AVATAR", raising=False)
    assert StorkLiveAvatar().avatar == "a"
    assert StorkLiveAvatar(avatar="c").avatar == "c"
    assert StorkLiveAvatar(avatar="https://x.example/me.json").avatar == "https://x.example/me"
    monkeypatch.setenv("STORK_AVATAR", "d")
    assert StorkLiveAvatar().avatar == "d"
    for bad in ["http://x.example/me", "A B", "javascript:alert(1)", "https://x.example/me?v=2", "https://[x.example/me", "https://x.example", "https://x.example/", "https://x.example/dir/", "https://x.example/dir/.json", "https://x.json", "https://x.example/me?", "https://x.example/me#"]:
        with pytest.raises(ValueError):
            StorkLiveAvatar(avatar=bad)


def test_announces_and_passes_frames_through():
    async def run():
        avatar = StorkLiveAvatar(avatar="b")
        pushed = []

        async def push_frame(frame, direction=FrameDirection.DOWNSTREAM):
            pushed.append(frame)

        avatar.push_frame = push_frame
        base = type(avatar).__mro__[1].process_frame

        async def no_super(self, frame, direction):
            return None

        type(avatar).__mro__[1].process_frame = no_super
        try:
            text = TextFrame("hello")
            await avatar.process_frame(text, FrameDirection.DOWNSTREAM)
            assert pushed == [text]
            started = TTSStartedFrame()
            await avatar.process_frame(started, FrameDirection.DOWNSTREAM)
            assert pushed[1] is started
            assert isinstance(pushed[2], RTVIServerMessageFrame)
            assert pushed[2].data == {"type": MESSAGE_TYPE, "avatar": "b"}
            await avatar.set_avatar("c")
            assert pushed[3].data["avatar"] == "c"
        finally:
            type(avatar).__mro__[1].process_frame = base

    asyncio.run(run())
