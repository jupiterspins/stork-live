#
# Copyright (c) 2026, Stork
#
# SPDX-License-Identifier: Apache-2.0
#

"""Stork Live avatar processor for Pipecat.

A Stork Live avatar is drawn by the user's browser, and the lip movement is
worked out there from the bot's voice. So this processor produces no video and
changes no audio. It tells the client which avatar to draw, with an RTVI server
message, and passes every frame through unchanged.
"""

import os
import re
from urllib.parse import urlsplit

from pipecat.frames.frames import (
    BotStartedSpeakingFrame,
    ClientConnectedFrame,
    Frame,
    TTSStartedFrame,
)
from pipecat.processors.frame_processor import FrameDirection, FrameProcessor
from pipecat.processors.frameworks.rtvi.frames import RTVIServerMessageFrame

MESSAGE_TYPE = "stork-avatar"
DEFAULT_AVATAR = "a"
_LIBRARY_NAME = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")


class StorkLiveAvatar(FrameProcessor):
    """Names the Stork Live avatar the client should draw.

    Put it anywhere in the pipeline, for example just before
    ``transport.output()``. It needs no API key and starts no session with any
    server. The client draws the avatar with the ``stork-live`` npm package and
    moves its lips from the bot's audio track.

    The avatar name is sent when a client connects and again each time the bot
    starts to speak, so a client that joins late still receives it.

    Args:
        avatar: A face from Stork's free library (``"a"`` to ``"h"``), or the
            https address of an avatar file of your own, without its extension.
            Falls back to the ``STORK_AVATAR`` environment variable, then ``"a"``.
        **kwargs: Passed to ``FrameProcessor``.
    """

    def __init__(self, *, avatar: str | None = None, **kwargs):
        """Initialize the processor.

        Args:
            avatar: The avatar to draw. See the class description.
            **kwargs: Passed to ``FrameProcessor``.
        """
        super().__init__(**kwargs)
        self._avatar = _check_avatar(avatar or os.environ.get("STORK_AVATAR") or DEFAULT_AVATAR)

    @property
    def avatar(self) -> str:
        """The avatar the client is asked to draw."""
        return self._avatar

    async def set_avatar(self, avatar: str):
        """Switch to another avatar and tell the client at once.

        Args:
            avatar: A library face or the https address of your own avatar file.
        """
        self._avatar = _check_avatar(avatar)
        await self._announce()

    async def process_frame(self, frame: Frame, direction: FrameDirection):
        """Pass every frame through; announce the avatar at the right moments.

        Args:
            frame: The frame to process.
            direction: The direction the frame is travelling.
        """
        await super().process_frame(frame, direction)
        await self.push_frame(frame, direction)
        if isinstance(frame, (ClientConnectedFrame, TTSStartedFrame, BotStartedSpeakingFrame)):
            await self._announce()

    async def _announce(self):
        await self.push_frame(RTVIServerMessageFrame(data={"type": MESSAGE_TYPE, "avatar": self._avatar}))


def _check_avatar(avatar: str) -> str:
    avatar = avatar.strip()
    if _LIBRARY_NAME.match(avatar):
        return avatar
    if avatar.startswith("https://") and len(avatar) <= 500 and not re.search(r"\s", avatar):
        try:
            url = urlsplit(avatar)
        except ValueError as e:
            raise ValueError(f"the avatar address is not a valid URL: {e}") from e
        if "?" in avatar or "#" in avatar or not url.netloc:
            # the browser adds ".json" and ".bin" to the end of the address
            raise ValueError("the avatar address must not have a query string or fragment")
        path = re.sub(r"\.(json|bin)$", "", url.path)
        if not path or path.endswith("/"):
            raise ValueError(
                "the avatar address must end in the name of an avatar file, "
                "such as https://cdn.example/faces/me"
            )
        return re.sub(r"\.(json|bin)$", "", avatar)
    raise ValueError("avatar must be a Stork library face such as 'a', or the https address of your avatar file")
