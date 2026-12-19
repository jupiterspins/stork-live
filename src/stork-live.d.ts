/** Anything the avatar can lip-sync to. */
export type SpeechSource = HTMLMediaElement | MediaStream | MediaStreamTrack | AudioBuffer

export interface MountOptions {
  /** A library face by name ('a' to 'h'), or the address of your own avatar file without its extension. */
  avatar: string
  /** Your free site key from https://www.stork.ai/dashboard/live. Not needed on your own machine; on a real site without one the avatar shows a small band. */
  siteKey?: string
  /** Default `{ local: true }`: a small model in the page. `{ server: 'wss://…' }` uses a motion server instead. */
  motion?: { local: true | string } | { server: string }
  /** Seconds the sound is held back so lips and voice line up. Default about 0.3 for the in-page model. */
  delay?: number
  /** Address of the idle assets, when you host them yourself. */
  assets?: string
  /** How the head moves while the avatar is silent. 'natural' (default): a slow, small sway and breathing.
   *  'still': the head holds still and only breathes and blinks. 'track': the talking head movement at all times (before 0.2.1). */
  idle?: IdleMode
  /** How much the lips are smoothed between the model's 40 ms frames, 0 (as the model gives them) to 1. Default 0.8. */
  smooth?: number
  /** Most frames drawn per second, default 60; motion is blended between its 25 steps a second. Drops to 30 by itself on a slow device. */
  fps?: number
}

export type IdleMode = 'natural' | 'still' | 'track'

export class StorkLive {
  /** Loads the avatar and starts drawing. Resolves when the first frame is on screen. */
  static mount(canvas: HTMLCanvasElement, options: MountOptions): Promise<StorkLive>
  /** Plays the sound and moves the lips in step with it. For a file or buffer, resolves when the sound ends. */
  speak(source: SpeechSource, options?: { seconds?: number }): Promise<void>
  /** Stops speaking; the avatar goes back to idling. */
  stop(): void
  /** Changes how the head moves while the avatar is silent; see `MountOptions.idle`. */
  setIdle(mode: IdleMode): void
  /** Stops drawing and frees the worker. */
  destroy(): void
  /** The audio context in use. Set it to one you opened in a click handler before the first `speak`. */
  ctx?: AudioContext
  /** Lip frames shown on time, and frames that arrived too late to show, since the last `speak`. */
  stats: { drawn: number; late: number }
  /** Size of the avatar file in bytes. */
  bytes: number
}
