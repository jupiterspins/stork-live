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
  /** Your free site key from https://www.stork.ai/dashboard/live, issued for your app's identifier. A development build needs none; a release build without one shows a small band. */
  siteKey?: string
  style?: StyleProp<ViewStyle>
  /** Colour behind the avatar while it loads. */
  background?: string
  /** Which form draws the avatar. Default: the native view when the app was built with it, otherwise the web view. */
  renderer?: 'native' | 'webview'
  /** Web view only: address of the Stork Live web client, if you host it yourself. */
  clientUrl?: string
  onReady?: (info: { avatar: string; loadMs: number }) => void
  /** The second argument is given by the native view when speech ends: lip frames shown on time and late. */
  onSpeaking?: (speaking: boolean, stats?: { lipFramesDrawn?: number; lipFramesLate?: number }) => void
  onError?: (error: Error) => void
  /** Web view only: extra props for the underlying WebView. */
  webViewProps?: Partial<WebViewProps>
}

export const StorkLiveAvatar: ForwardRefExoticComponent<StorkLiveAvatarProps & RefAttributes<StorkLiveAvatarHandle>>
/** True when this app was built with the native view (not in Expo Go). */
export function hasNativeView(): boolean
export const StorkLiveNativeAvatar: typeof StorkLiveAvatar
export const StorkLiveWebAvatar: typeof StorkLiveAvatar
export default StorkLiveAvatar
export function bridgeHtml(options?: { avatar?: string; siteKey?: string; debug?: boolean; clientUrl?: string; background?: string }): string
