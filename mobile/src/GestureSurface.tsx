import React, { useMemo, useRef, useState } from 'react';
import { Animated, Easing, PanResponder, StyleSheet, Text, View } from 'react-native';
import { press, tick } from './haptics';

const AXIS_LOCK = 14;
const SEEK_STEP = 56;
const VOLUME_STEP = 34;

type Props = {
  enabled: boolean;
  onSeek: (direction: -1 | 1) => void;
  onVolume: (direction: -1 | 1) => void;
  onTap: () => void;
};

/**
 * Eyes-on-the-TV surface: horizontal drag clicks through seek steps,
 * vertical drag through volume steps, each step with a haptic detent.
 */
export function GestureSurface({ enabled, onSeek, onVolume, onTap }: Props) {
  const [flash, setFlash] = useState('');
  const flashOpacity = useRef(new Animated.Value(0)).current;

  const latest = useRef({ enabled, onSeek, onVolume, onTap });
  latest.current = { enabled, onSeek, onVolume, onTap };

  const axis = useRef<'x' | 'y' | null>(null);
  const consumed = useRef(0);
  const seekTotal = useRef(0);

  function show(label: string) {
    setFlash(label);
    flashOpacity.stopAnimation();
    flashOpacity.setValue(1);
    Animated.timing(flashOpacity, {
      toValue: 0,
      duration: 900,
      delay: 250,
      easing: Easing.out(Easing.poly(4)),
      useNativeDriver: true,
    }).start();
  }

  const responder = useMemo(
    () =>
      PanResponder.create({
        onStartShouldSetPanResponder: () => true,
        onMoveShouldSetPanResponder: () => true,
        onPanResponderTerminationRequest: () => false,
        onPanResponderGrant: () => {
          axis.current = null;
          consumed.current = 0;
          seekTotal.current = 0;
        },
        onPanResponderMove: (_evt, g) => {
          if (!latest.current.enabled) return;
          if (!axis.current) {
            if (Math.max(Math.abs(g.dx), Math.abs(g.dy)) < AXIS_LOCK) return;
            axis.current = Math.abs(g.dx) >= Math.abs(g.dy) ? 'x' : 'y';
          }
          const travel = axis.current === 'x' ? g.dx : -g.dy;
          const step = axis.current === 'x' ? SEEK_STEP : VOLUME_STEP;
          const target = Math.trunc(travel / step);
          while (consumed.current !== target) {
            const dir: -1 | 1 = target > consumed.current ? 1 : -1;
            consumed.current += dir;
            tick();
            if (axis.current === 'x') {
              seekTotal.current += dir * 5;
              latest.current.onSeek(dir);
              const s = seekTotal.current;
              show(`${s > 0 ? '+' : s < 0 ? '−' : ''}${Math.abs(s)} s`);
            } else {
              latest.current.onVolume(dir);
              show(dir > 0 ? 'Louder' : 'Quieter');
            }
          }
        },
        onPanResponderRelease: (_evt, g) => {
          if (!latest.current.enabled) return;
          if (!axis.current && Math.hypot(g.dx, g.dy) < AXIS_LOCK) {
            press();
            latest.current.onTap();
            show('Play · Pause');
          }
        },
      }),
    []
  );

  return (
    <View style={[styles.surface, !enabled && styles.disabled]} {...responder.panHandlers}>
      <View style={styles.crossH} pointerEvents="none" />
      <View style={styles.crossV} pointerEvents="none" />
      <Text style={[styles.edge, styles.edgeTop]} pointerEvents="none">louder</Text>
      <Text style={[styles.edge, styles.edgeBottom]} pointerEvents="none">quieter</Text>
      <Text style={[styles.edge, styles.edgeLeft]} pointerEvents="none">−5</Text>
      <Text style={[styles.edge, styles.edgeRight]} pointerEvents="none">+5</Text>
      <Animated.Text style={[styles.flash, { opacity: flashOpacity }]} pointerEvents="none">
        {flash}
      </Animated.Text>
    </View>
  );
}

const LINE = 'rgba(212, 162, 76, 0.1)';
const EDGE = 'rgba(190, 165, 125, 0.42)';

const styles = StyleSheet.create({
  surface: {
    flex: 1,
    minHeight: 120,
    borderRadius: 22,
    borderWidth: StyleSheet.hairlineWidth,
    borderColor: 'rgba(212, 162, 76, 0.22)',
    backgroundColor: 'rgba(14, 11, 8, 0.4)',
    alignItems: 'center',
    justifyContent: 'center',
    overflow: 'hidden',
  },
  disabled: {
    opacity: 0.35,
  },
  crossH: {
    position: 'absolute',
    left: 40,
    right: 40,
    height: 1,
    backgroundColor: LINE,
  },
  crossV: {
    position: 'absolute',
    top: 28,
    bottom: 28,
    width: 1,
    backgroundColor: LINE,
  },
  edge: {
    position: 'absolute',
    color: EDGE,
    fontSize: 12,
    fontWeight: '600',
    letterSpacing: 1.2,
    textTransform: 'uppercase',
  },
  edgeTop: { top: 10 },
  edgeBottom: { bottom: 10 },
  edgeLeft: { left: 14, letterSpacing: 0.4, fontSize: 14 },
  edgeRight: { right: 14, letterSpacing: 0.4, fontSize: 14 },
  flash: {
    color: 'rgba(246, 226, 190, 0.96)',
    fontSize: 34,
    fontWeight: '600',
    letterSpacing: 0.5,
    fontVariant: ['tabular-nums'],
    backgroundColor: 'rgba(14, 11, 8, 0.82)',
    paddingHorizontal: 14,
    borderRadius: 12,
    overflow: 'hidden',
  },
});
