from dotenv import load_dotenv
from livekit import agents
from livekit.agents import Agent, AgentSession
from livekit.plugins import openai

load_dotenv()  # LIVEKIT_URL, LIVEKIT_API_KEY, LIVEKIT_API_SECRET, OPENAI_API_KEY


# An ordinary LiveKit voice agent. Nothing here knows about the avatar: the page draws it.
async def entrypoint(ctx: agents.JobContext):
    await ctx.connect()
    session = AgentSession(llm=openai.realtime.RealtimeModel(voice="marin"))
    await session.start(room=ctx.room, agent=Agent(instructions="You are a friendly presenter. Keep answers short."))
    await ctx.wait_for_participant()
    await session.generate_reply(instructions="Greet the user in one sentence and ask how you can help.")


if __name__ == "__main__":
    agents.cli.run_app(agents.WorkerOptions(entrypoint_fnc=entrypoint))
