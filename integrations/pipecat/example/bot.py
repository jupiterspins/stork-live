import os

from dotenv import load_dotenv
from pipecat.frames.frames import TTSSpeakFrame
from pipecat.pipeline.pipeline import Pipeline
from pipecat.pipeline.runner import PipelineRunner
from pipecat.pipeline.task import PipelineTask
from pipecat.runner.types import RunnerArguments
from pipecat.runner.utils import create_transport
from pipecat.services.openai.tts import OpenAITTSService
from pipecat.transports.base_transport import TransportParams

from pipecat_stork import StorkLiveAvatar

load_dotenv()  # OPENAI_API_KEY

GREETING = (
    "Hello, I am a Pipecat bot speaking through a Stork Live avatar. "
    "My voice travels over WebRTC and the page moves my lips to match it."
)


# The smallest bot that speaks. Put your own speech-to-text and LLM between transport.input() and tts.
async def bot(runner_args: RunnerArguments):
    transport = await create_transport(
        runner_args,
        {"webrtc": lambda: TransportParams(audio_in_enabled=True, audio_out_enabled=True)},
    )
    tts = OpenAITTSService(api_key=os.environ["OPENAI_API_KEY"])

    # Tell the page which face to draw. No video is produced and the audio is not touched:
    # the browser draws the avatar and moves its lips from the bot's voice.
    avatar = StorkLiveAvatar(avatar="b")  # "a" to "d" are free; or the https address of your own avatar

    task = PipelineTask(Pipeline([transport.input(), tts, avatar, transport.output()]))

    @transport.event_handler("on_client_connected")
    async def on_connected(transport, client):
        await task.queue_frames([TTSSpeakFrame(GREETING)])

    @transport.event_handler("on_client_disconnected")
    async def on_disconnected(transport, client):
        await task.cancel()

    await PipelineRunner(handle_sigint=runner_args.handle_sigint).run(task)


if __name__ == "__main__":
    from pipecat.runner.run import main  # serves POST /api/offer on port 7860

    main()
