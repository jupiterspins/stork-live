import type { ForwardRefExoticComponent, RefAttributes } from 'react'
import type { StyleProp, ViewStyle } from 'react-native'
import type { WebViewProps } from 'react-native-webview'

export interface StorkLiveAvatarHandle {
  /** Play an audio file by address and lip-sync to it. */
  speak(source: { url: string }): void
  /** Feed live audio: 16-bit mono PCM, base64, at `sampleRate` (default 24000). */
  pushAudio(base64Pcm16: string, sampleRate?: number): void
  /** Stop speaking and drop queued audio. */
  stop(): void
}

export interface StorkLiveAvatarProps {
  /** A library face ('a' to 'h'), or the https address of your own avatar file without its extension. */
  avatar?: string
  style?: StyleProp<ViewStyle>
  /** Colour behind the avatar while it loads. */
  background?: string
  /** Address of the Stork Live web client, if you host it yourself. */
  clientUrl?: string
  onReady?: (info: { avatar: string; loadMs: number }) => void
  onSpeaking?: (speaking: boolean) => void
  onError?: (error: Error) => void
  /** Extra props for the underlying WebView. */
  webViewProps?: Partial<WebViewProps>
}

export const StorkLiveAvatar: ForwardRefExoticComponent<StorkLiveAvatarProps & RefAttributes<StorkLiveAvatarHandle>>
export default StorkLiveAvatar
export function bridgeHtml(options?: { avatar?: string; clientUrl?: string; background?: string }): string
