import React, { useRef, useState } from 'react';
import {
  View,
  Text,
  TextInput,
  StyleSheet,
  LayoutAnimation,
  Platform,
  UIManager,
  Pressable,
  Keyboard,
} from 'react-native';
import { TouchPad } from './TouchPad';
import { GestureSurface } from './GestureSurface';
import { PlayPauseIcon, SeekIcon, VolumeIcon } from './icons';
import { useRepeatPress } from './useRepeatPress';
import { press, thud } from './haptics';

if (Platform.OS === 'android' && UIManager.setLayoutAnimationEnabledExperimental) {
  UIManager.setLayoutAnimationEnabledExperimental(true);
}

const AMBER = '#d4a24c';
const AMBER_SOFT = 'rgba(212, 162, 76, 0.16)';
const AMBER_LINE = 'rgba(212, 162, 76, 0.28)';
const INK = 'rgba(18, 14, 10, 0.88)';
const CREAM = 'rgba(244, 228, 198, 0.94)';
const CREAM_DIM = 'rgba(180, 160, 130, 0.72)';
const EMBER = '#e0684a';

type BtnState = 'ok' | 'error';
export type VideoPlayToolId = 'none' | 'trackpad' | 'type';

type Props = {
  connected: boolean;
  macName?: string | null;
  activeApp?: string | null;
  /** Short-lived failure message from the Mac, shown in the status strip. */
  notice?: string | null;
  trackpadSensitivity?: number;
  tool: VideoPlayToolId;
  onToolChange: (tool: VideoPlayToolId) => void;
  btnStates: Record<string, BtnState>;
  /** `feedbackKey` names the button that should flash on ack when the id alone is ambiguous. */
  onAction: (id: string, payload?: Record<string, unknown>, feedbackKey?: string) => void;
  onPointerMove: (dx: number, dy: number) => void;
  lockScreenOn?: boolean;
  onToggleLockScreen?: () => void;
};

const POINTER_CONTROLS = [
  { id: 'pointer-click-left', label: 'Click', key: 'pointer-click-left' },
  { id: 'pointer-click-right', label: 'Right', key: 'pointer-click-right' },
  { id: 'type-key', label: 'Esc', payload: { key: 'escape' }, key: 'type-key-escape' },
] as const;

function stateStyle(state?: BtnState) {
  if (state === 'ok') return styles.keyOk;
  if (state === 'error') return styles.keyError;
  return null;
}

export function VideoPlayScreen({
  connected,
  macName,
  activeApp,
  notice,
  trackpadSensitivity,
  tool,
  onToolChange,
  btnStates,
  onAction,
  onPointerMove,
  lockScreenOn = false,
  onToggleLockScreen,
}: Props) {
  const [draft, setDraft] = useState('');
  const syncedRef = useRef('');
  const inputRef = useRef<TextInput>(null);

  function dismissKeyboard() {
    inputRef.current?.blur();
    Keyboard.dismiss();
  }

  function fire(id: string, payload?: Record<string, unknown>) {
    if (!connected) return;
    onAction(id, payload);
  }

  const seekBack = useRepeatPress(() => {
    press();
    fire('video-seek-back');
  });
  const seekForward = useRepeatPress(() => {
    press();
    fire('video-seek-forward');
  });
  const volumeDown = useRepeatPress(() => {
    press();
    fire('volume-down');
  });
  const volumeUp = useRepeatPress(() => {
    press();
    fire('volume-up');
  });

  function toggleTool(next: VideoPlayToolId) {
    LayoutAnimation.configureNext(LayoutAnimation.Presets.easeInEaseOut);
    const closing = tool === next;
    if (closing || next !== 'type') dismissKeyboard();
    press();
    onToolChange(closing ? 'none' : next);
  }

  function handleDraftChange(next: string) {
    setDraft(next);
    if (!connected) {
      syncedRef.current = next;
      return;
    }

    const prev = syncedRef.current;
    let i = 0;
    const max = Math.min(prev.length, next.length);
    while (i < max && prev.charAt(i) === next.charAt(i)) i += 1;

    const deletions = prev.length - i;
    const insert = next.slice(i);

    if (deletions > 0) onAction('type-key', { key: 'backspace', count: deletions });
    if (insert) onAction('type-text', { text: insert });
    syncedRef.current = next;
  }

  function pressEnter() {
    if (connected) onAction('type-key', { key: 'enter' });
    dismissKeyboard();
  }

  const iconColor = connected ? CREAM : CREAM_DIM;

  return (
    <View style={styles.root}>
      <View style={styles.status} accessibilityLiveRegion="polite">
        <View style={[styles.statusDot, connected ? styles.statusDotOn : styles.statusDotOff]} />
        {connected ? (
          <Text style={styles.statusText} numberOfLines={1}>
            <Text style={styles.statusMac}>{macName || 'Mac'}</Text>
            {notice ? (
              <Text style={styles.statusNotice}>{`  ·  ${notice}`}</Text>
            ) : activeApp ? (
              <Text>{`  ·  ${activeApp}`}</Text>
            ) : null}
          </Text>
        ) : (
          <Text style={[styles.statusText, styles.statusNotice]} numberOfLines={1}>
            Mac unreachable · reconnecting…
          </Text>
        )}
      </View>

      {tool === 'trackpad' ? (
        <View style={styles.trackpadPanel}>
          <TouchPad
            enabled={connected}
            sensitivity={trackpadSensitivity}
            onMove={onPointerMove}
            onTap={() => onAction('pointer-click-left')}
            onRightTap={() => onAction('pointer-click-right')}
            onScroll={(lines) => onAction('pointer-scroll', { dy: lines })}
            style={styles.touchPad}
          />
          <View style={styles.pointerRow}>
            {POINTER_CONTROLS.map((control) => {
              const state = btnStates[control.key] ?? btnStates[control.id];
              return (
                <Pressable
                  key={control.key}
                  style={({ pressed }) => [
                    styles.sideKey,
                    stateStyle(state),
                    !connected && styles.keyDisabled,
                    pressed && styles.keyPressed,
                  ]}
                  onPress={() => {
                    press();
                    onAction(control.id, 'payload' in control ? control.payload : undefined);
                  }}
                  disabled={!connected}
                >
                  <Text style={styles.sideKeyLabel}>{control.label}</Text>
                </Pressable>
              );
            })}
          </View>
        </View>
      ) : null}

      {tool === 'type' ? (
        <View style={styles.typeRow}>
          <TextInput
            ref={inputRef}
            value={draft}
            onChangeText={handleDraftChange}
            placeholder="Type on Mac…"
            placeholderTextColor={CREAM_DIM}
            style={styles.typeInput}
            editable={connected}
            autoCapitalize="none"
            autoCorrect={false}
            autoFocus
            returnKeyType="done"
            blurOnSubmit
            onSubmitEditing={pressEnter}
          />
          <Pressable
            style={({ pressed }) => [
              styles.enterKey,
              !connected && styles.keyDisabled,
              pressed && styles.keyPressed,
            ]}
            onPress={pressEnter}
            disabled={!connected}
          >
            <Text style={styles.enterKeyLabel}>↵</Text>
          </Pressable>
        </View>
      ) : null}

      {tool === 'none' ? (
        <GestureSurface
          enabled={connected}
          onSeek={(dir) => fire(dir > 0 ? 'video-seek-forward' : 'video-seek-back')}
          onVolume={(dir) => fire(dir > 0 ? 'volume-up' : 'volume-down')}
          onTap={() => fire('video-play-pause')}
        />
      ) : tool === 'type' ? (
        <Pressable style={styles.flexGrow} onPress={dismissKeyboard} accessible={false} />
      ) : null}

      <View style={styles.transport}>
        <Pressable
          style={({ pressed }) => [
            styles.seekKey,
            stateStyle(btnStates['video-seek-back']),
            !connected && styles.keyDisabled,
            pressed && styles.keyPressed,
          ]}
          onPressIn={() => {
            dismissKeyboard();
            seekBack.onPressIn();
          }}
          onPressOut={seekBack.onPressOut}
          disabled={!connected}
          accessibilityLabel="Back 5 seconds"
        >
          <SeekIcon direction={-1} color={iconColor} />
          <Text style={styles.seekLabel}>5</Text>
        </Pressable>

        <Pressable
          style={({ pressed }) => [
            styles.playKey,
            stateStyle(btnStates['video-play-pause']),
            !connected && styles.keyDisabled,
            pressed && styles.playKeyPressed,
          ]}
          onPress={() => {
            dismissKeyboard();
            thud();
            onAction('video-play-pause');
          }}
          disabled={!connected}
          accessibilityLabel="Play or pause"
        >
          <PlayPauseIcon color={iconColor} />
        </Pressable>

        <Pressable
          style={({ pressed }) => [
            styles.seekKey,
            stateStyle(btnStates['video-seek-forward']),
            !connected && styles.keyDisabled,
            pressed && styles.keyPressed,
          ]}
          onPressIn={() => {
            dismissKeyboard();
            seekForward.onPressIn();
          }}
          onPressOut={seekForward.onPressOut}
          disabled={!connected}
          accessibilityLabel="Forward 5 seconds"
        >
          <SeekIcon direction={1} color={iconColor} />
          <Text style={styles.seekLabel}>5</Text>
        </Pressable>
      </View>

      <View style={styles.volumeRow}>
        <Pressable
          style={({ pressed }) => [
            styles.volKey,
            stateStyle(btnStates['volume-down']),
            !connected && styles.keyDisabled,
            pressed && styles.keyPressed,
          ]}
          onPressIn={() => {
            dismissKeyboard();
            volumeDown.onPressIn();
          }}
          onPressOut={volumeDown.onPressOut}
          disabled={!connected}
          accessibilityLabel="Volume down"
        >
          <VolumeIcon kind="down" color={iconColor} />
        </Pressable>
        <Pressable
          style={({ pressed }) => [
            styles.volKey,
            styles.volKeyMid,
            stateStyle(btnStates.mute),
            !connected && styles.keyDisabled,
            pressed && styles.keyPressed,
          ]}
          onPress={() => {
            dismissKeyboard();
            press();
            onAction('mute');
          }}
          disabled={!connected}
          accessibilityLabel="Mute"
        >
          <VolumeIcon kind="mute" color={iconColor} />
        </Pressable>
        <Pressable
          style={({ pressed }) => [
            styles.volKey,
            stateStyle(btnStates['volume-up']),
            !connected && styles.keyDisabled,
            pressed && styles.keyPressed,
          ]}
          onPressIn={() => {
            dismissKeyboard();
            volumeUp.onPressIn();
          }}
          onPressOut={volumeUp.onPressOut}
          disabled={!connected}
          accessibilityLabel="Volume up"
        >
          <VolumeIcon kind="up" color={iconColor} />
        </Pressable>
      </View>

      <View style={styles.toolRow}>
        <Pressable
          style={({ pressed }) => [
            styles.toolChip,
            tool === 'trackpad' && styles.toolChipOn,
            pressed && styles.keyPressed,
          ]}
          onPress={() => toggleTool('trackpad')}
        >
          <Text style={[styles.toolChipText, tool === 'trackpad' && styles.toolChipTextOn]}>
            Trackpad
          </Text>
        </Pressable>
        <Pressable
          style={({ pressed }) => [
            styles.toolChip,
            tool === 'type' && styles.toolChipOn,
            pressed && styles.keyPressed,
          ]}
          onPress={() => toggleTool('type')}
        >
          <Text style={[styles.toolChipText, tool === 'type' && styles.toolChipTextOn]}>
            Type
          </Text>
        </Pressable>
        <Pressable
          style={({ pressed }) => [
            styles.toolChip,
            stateStyle(btnStates.fullscreen),
            !connected && styles.keyDisabled,
            pressed && styles.keyPressed,
          ]}
          onPress={() => {
            dismissKeyboard();
            press();
            onAction('type-text', { text: 'f' }, 'fullscreen');
          }}
          disabled={!connected}
          accessibilityLabel="Toggle fullscreen in the video player"
        >
          <Text style={styles.toolChipText}>Fullscreen</Text>
        </Pressable>
        <Pressable
          style={({ pressed }) => [
            styles.toolChip,
            lockScreenOn && styles.toolChipOn,
            !connected && styles.keyDisabled,
            pressed && styles.keyPressed,
          ]}
          onPress={() => {
            dismissKeyboard();
            press();
            onToggleLockScreen?.();
          }}
          disabled={!connected || !onToggleLockScreen}
          accessibilityLabel="Show remote on the lock screen"
        >
          <Text style={[styles.toolChipText, lockScreenOn && styles.toolChipTextOn]}>
            Lock
          </Text>
        </Pressable>
      </View>
    </View>
  );
}

const styles = StyleSheet.create({
  flexGrow: { flex: 1, minHeight: 8 },
  root: {
    flex: 1,
    paddingHorizontal: 18,
    paddingBottom: 10,
    paddingTop: 2,
    gap: 12,
  },
  status: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 8,
    paddingHorizontal: 4,
    minHeight: 20,
  },
  statusDot: {
    width: 7,
    height: 7,
    borderRadius: 4,
  },
  statusDotOn: {
    backgroundColor: AMBER,
  },
  statusDotOff: {
    backgroundColor: EMBER,
  },
  statusText: {
    flex: 1,
    color: CREAM_DIM,
    fontSize: 13,
    letterSpacing: 0.2,
  },
  statusMac: {
    color: CREAM,
    fontWeight: '600',
  },
  statusNotice: {
    color: EMBER,
    fontWeight: '600',
  },
  trackpadPanel: {
    flex: 1,
    gap: 10,
    minHeight: 280,
  },
  touchPad: {
    flex: 1,
    minHeight: 260,
  },
  pointerRow: {
    flexDirection: 'row',
    gap: 8,
  },
  sideKey: {
    flex: 1,
    minHeight: 48,
    borderRadius: 14,
    borderWidth: 1,
    borderColor: AMBER_LINE,
    backgroundColor: INK,
    alignItems: 'center',
    justifyContent: 'center',
  },
  sideKeyLabel: {
    color: CREAM,
    fontSize: 15,
    fontWeight: '600',
  },
  typeRow: {
    flexDirection: 'row',
    gap: 8,
    alignItems: 'center',
  },
  typeInput: {
    flex: 1,
    minHeight: 52,
    borderRadius: 16,
    borderWidth: 1,
    borderColor: AMBER_LINE,
    backgroundColor: INK,
    color: CREAM,
    paddingHorizontal: 16,
    fontSize: 17,
  },
  enterKey: {
    width: 56,
    minHeight: 52,
    borderRadius: 16,
    borderWidth: 1,
    borderColor: 'rgba(212, 162, 76, 0.45)',
    backgroundColor: AMBER_SOFT,
    alignItems: 'center',
    justifyContent: 'center',
  },
  enterKeyLabel: {
    color: CREAM,
    fontSize: 22,
    fontWeight: '500',
  },
  transport: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
  },
  seekKey: {
    flex: 1,
    minHeight: 88,
    borderRadius: 22,
    borderWidth: 1,
    borderColor: AMBER_LINE,
    backgroundColor: INK,
    alignItems: 'center',
    justifyContent: 'center',
    gap: 2,
  },
  seekLabel: {
    color: CREAM_DIM,
    fontSize: 13,
    fontWeight: '700',
    letterSpacing: 0.5,
    fontVariant: ['tabular-nums'],
  },
  playKey: {
    width: 118,
    height: 118,
    borderRadius: 59,
    borderWidth: 1.5,
    borderColor: 'rgba(212, 162, 76, 0.55)',
    backgroundColor: 'rgba(212, 162, 76, 0.2)',
    alignItems: 'center',
    justifyContent: 'center',
  },
  playKeyPressed: {
    backgroundColor: 'rgba(212, 162, 76, 0.34)',
    transform: [{ scale: 0.97 }],
  },
  volumeRow: {
    flexDirection: 'row',
    gap: 10,
  },
  volKey: {
    flex: 1,
    minHeight: 56,
    borderRadius: 16,
    borderWidth: 1,
    borderColor: AMBER_LINE,
    backgroundColor: INK,
    alignItems: 'center',
    justifyContent: 'center',
  },
  volKeyMid: {
    flex: 1.15,
  },
  toolRow: {
    flexDirection: 'row',
    gap: 6,
    paddingTop: 2,
  },
  toolChip: {
    flex: 1,
    minHeight: 44,
    borderRadius: 999,
    borderWidth: 1,
    borderColor: 'rgba(212, 162, 76, 0.2)',
    backgroundColor: 'rgba(18, 14, 10, 0.55)',
    alignItems: 'center',
    justifyContent: 'center',
    paddingHorizontal: 4,
  },
  toolChipOn: {
    borderColor: 'rgba(212, 162, 76, 0.5)',
    backgroundColor: AMBER_SOFT,
  },
  toolChipText: {
    color: CREAM_DIM,
    fontSize: 13,
    fontWeight: '600',
  },
  toolChipTextOn: {
    color: CREAM,
  },
  keyPressed: {
    opacity: 0.82,
  },
  keyOk: {
    borderColor: 'rgba(232, 196, 120, 0.9)',
    backgroundColor: 'rgba(60, 44, 18, 0.85)',
  },
  keyError: {
    borderColor: EMBER,
    backgroundColor: 'rgba(56, 18, 10, 0.82)',
  },
  keyDisabled: {
    opacity: 0.35,
  },
});
