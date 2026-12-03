import type { AttachOptions, Attached } from './livekit.js'

export const MESSAGE_TYPE: 'stork-avatar'

/** Draws the face a Pipecat bot names and follows the bot's voice. `client` is a PipecatClient; call before `client.connect()`. */
export function attachToPipecat(client: unknown, canvas: HTMLCanvasElement, options?: AttachOptions): Attached
