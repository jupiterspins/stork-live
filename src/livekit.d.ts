import type { MountOptions, StorkLive } from './stork-live.js'

export const ATTRIBUTE_AVATAR: 'stork.avatar'

export interface AttachOptions extends Partial<Omit<MountOptions, 'avatar'>> {
  /** A face to show at once, before the agent names one. Without it, the helper waits for the agent. */
  avatar?: string
  /** An AudioContext you opened in a click handler, so sound is allowed to start. */
  audioContext?: AudioContext
  /** Called each time a face is on screen, with its name. */
  onAvatar?: (avatar: string, live: StorkLive) => void
  onError?: (error: Error) => void
}

export interface Attached {
  readonly live: StorkLive | null
  readonly canvas: HTMLCanvasElement
  readonly avatar: string | null
  detach(): void
}

/** Draws the face a LiveKit agent names and follows the agent's voice. `room` is a livekit-client Room. */
export function attachToRoom(
  room: unknown,
  canvas: HTMLCanvasElement,
  options?: AttachOptions & { /** Follow this participant instead of the agent. */ identity?: string },
): Promise<Attached>
