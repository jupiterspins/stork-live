import type { CSSProperties, ReactElement } from 'react'
import type { MountOptions, SpeechSource, StorkLive } from './stork-live.js'

export interface StorkLiveAvatarProps extends Pick<MountOptions, 'motion' | 'delay' | 'siteKey' | 'idle' | 'smooth' | 'fps'> {
  avatar?: string
  /** What the avatar should speak; change it to speak something else, pass null to stop. */
  audio?: SpeechSource | null
  onReady?: (live: StorkLive) => void
  onError?: (error: unknown) => void
  style?: CSSProperties
  className?: string
}

export function StorkLiveAvatar(props: StorkLiveAvatarProps): ReactElement
