import React, { useRef, useMemo, useState } from 'react';
import {
  View,
  Text,
  PanResponder,
  StyleSheet,
  ViewStyle,
  StyleProp,
  LayoutChangeEvent,
} from 'react-native';
import { TRACKPAD_SENSITIVITY_DEFAULT } from './settings';
import { press } from './haptics';

const TAP_SLOP = 12;
/** Rightmost portion of the pad → secondary (right) click */
const RIGHT_ZONE = 0.28;
/** Finger travel (pt) per scroll line in two-finger mode. */
const SCROLL_STEP = 9;

type Props = {
  enabled: boolean;
  sensitivity?: number;
  onMove: (dx: number, dy: number) => void;
  onTap: () => void;
  onRightTap?: () => void;
  /** Lines to scroll; positive follows the fingers moving down (natural scrolling). */
  onScroll?: (lines: number) => void;
  style?: StyleProp<ViewStyle>;
};

type Touch = { pageX: number; pageY: number };

function centroid(touches: ReadonlyArray<Touch>) {
  let x = 0;
  let y = 0;
  for (const t of touches) {
    x += t.pageX;
    y += t.pageY;
  }
  return { x: x / touches.length, y: y / touches.length };
}

/**
 * Movement uses pageX/pageY so deltas keep flowing when the finger
 * sits on the top/bottom edge of the pad (locationY clamps there → dy=0).
 * Right-click zone still uses locationX at grant time.
 */
export function TouchPad({
  enabled,
  sensitivity = TRACKPAD_SENSITIVITY_DEFAULT,
  onMove,
  onTap,
  onRightTap,
  onScroll,
  style,
}: Props) {
  const enabledRef = useRef(enabled);
  const sensitivityRef = useRef(sensitivity);
  const onMoveRef = useRef(onMove);
  const onTapRef = useRef(onTap);
  const onRightTapRef = useRef(onRightTap);
  const onScrollRef = useRef(onScroll);

  const lastPage = useRef({ x: 0, y: 0 });
  const startLocalX = useRef(0);
  const remainder = useRef({ x: 0, y: 0 });
  const moved = useRef(false);
  const widthRef = useRef(0);
  const touchCount = useRef(0);
  const maxTouches = useRef(0);
  const scrollRemainder = useRef(0);

  const [width, setWidth] = useState(0);

  enabledRef.current = enabled;
  sensitivityRef.current = sensitivity;
  onMoveRef.current = onMove;
  onTapRef.current = onTap;
  onRightTapRef.current = onRightTap;
  onScrollRef.current = onScroll;
  widthRef.current = width;

  const panResponder = useMemo(
    () =>
      PanResponder.create({
        onStartShouldSetPanResponder: () => true,
        onMoveShouldSetPanResponder: () => true,
        onPanResponderTerminationRequest: () => false,
        onPanResponderGrant: (evt) => {
          moved.current = false;
          remainder.current = { x: 0, y: 0 };
          scrollRemainder.current = 0;
          const { locationX, pageX, pageY, touches } = evt.nativeEvent;
          startLocalX.current = locationX;
          touchCount.current = Math.max(1, touches.length);
          maxTouches.current = touchCount.current;
          lastPage.current = touches.length > 1 ? centroid(touches) : { x: pageX, y: pageY };
        },
        onPanResponderMove: (evt, gestureState) => {
          if (!enabledRef.current) return;

          const { touches } = evt.nativeEvent;
          const count = Math.max(1, touches.length);
          maxTouches.current = Math.max(maxTouches.current, count);
          const point = count > 1 ? centroid(touches) : { x: evt.nativeEvent.pageX, y: evt.nativeEvent.pageY };
          if (count !== touchCount.current) {
            // A finger landed or lifted: re-anchor so the centroid jump isn't read as motion.
            touchCount.current = count;
            lastPage.current = point;
            return;
          }

          if (count > 1) {
            scrollRemainder.current += point.y - lastPage.current.y;
            lastPage.current = point;
            const lines = Math.trunc(scrollRemainder.current / SCROLL_STEP);
            if (lines !== 0) {
              scrollRemainder.current -= lines * SCROLL_STEP;
              moved.current = true;
              onScrollRef.current?.(lines);
            }
            return;
          }

          const { x: pageX, y: pageY } = point;
          const gain = sensitivityRef.current;
          remainder.current.x += (pageX - lastPage.current.x) * gain;
          remainder.current.y += (pageY - lastPage.current.y) * gain;
          lastPage.current = { x: pageX, y: pageY };

          if (Math.hypot(gestureState.dx, gestureState.dy) > TAP_SLOP) {
            moved.current = true;
          }

          const dx = Math.trunc(remainder.current.x);
          const dy = Math.trunc(remainder.current.y);
          remainder.current.x -= dx;
          remainder.current.y -= dy;

          if (dx === 0 && dy === 0) return;
          moved.current = true;
          onMoveRef.current(dx, dy);
        },
        onPanResponderRelease: (_evt, gestureState) => {
          const travel = Math.hypot(gestureState.dx, gestureState.dy);
          if (moved.current || travel > TAP_SLOP) return;
          if (!enabledRef.current) return;

          const w = widthRef.current;
          const inRight = w > 0 && startLocalX.current >= w * (1 - RIGHT_ZONE);
          const twoFinger = maxTouches.current > 1;

          press();
          if ((inRight || twoFinger) && onRightTapRef.current) {
            onRightTapRef.current();
          } else {
            onTapRef.current();
          }
        },
        onPanResponderTerminate: () => {
          moved.current = false;
        },
      }),
    []
  );

  function onLayout(e: LayoutChangeEvent) {
    setWidth(e.nativeEvent.layout.width);
  }

  const zoneLeft = width > 0 ? width * (1 - RIGHT_ZONE) : undefined;

  return (
    <View
      style={[styles.pad, !enabled && styles.padDisabled, style]}
      onLayout={onLayout}
      {...panResponder.panHandlers}
    >
      {zoneLeft != null ? (
        <View style={[styles.rightZone, { left: zoneLeft }]} pointerEvents="none">
          <Text style={styles.rightLabel}>R</Text>
        </View>
      ) : null}
      <View style={styles.gridH} pointerEvents="none" />
      <View style={styles.gridV} pointerEvents="none" />
      <Text style={styles.hint} pointerEvents="none">
        tap = click · two fingers = scroll{'\n'}two-finger tap or R = right-click
      </Text>
    </View>
  );
}

const styles = StyleSheet.create({
  pad: {
    flex: 1,
    minHeight: 260,
    borderRadius: 22,
    borderWidth: 1,
    borderColor: 'rgba(212, 162, 76, 0.24)',
    backgroundColor: 'rgba(12, 10, 8, 0.78)',
    overflow: 'hidden',
    alignItems: 'center',
    justifyContent: 'center',
  },
  padDisabled: {
    opacity: 0.35,
  },
  rightZone: {
    position: 'absolute',
    top: 0,
    right: 0,
    bottom: 0,
    backgroundColor: 'rgba(255, 120, 70, 0.14)',
    borderLeftWidth: StyleSheet.hairlineWidth,
    borderLeftColor: 'rgba(255, 140, 90, 0.5)',
    alignItems: 'center',
    justifyContent: 'center',
  },
  rightLabel: {
    color: 'rgba(255, 160, 120, 0.7)',
    fontSize: 16,
    fontWeight: '700',
  },
  gridH: {
    position: 'absolute',
    width: '72%',
    height: 1,
    backgroundColor: 'rgba(212, 162, 76, 0.1)',
  },
  gridV: {
    position: 'absolute',
    height: '58%',
    width: 1,
    backgroundColor: 'rgba(212, 162, 76, 0.1)',
  },
  hint: {
    color: 'rgba(160, 148, 128, 0.55)',
    fontSize: 11,
    lineHeight: 18,
    letterSpacing: 1.0,
    textTransform: 'uppercase',
    textAlign: 'center',
    paddingHorizontal: 16,
  },
});
