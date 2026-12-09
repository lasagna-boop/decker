import * as Haptics from 'expo-haptics';

function quietly(p: Promise<unknown>) {
  p.catch(() => {});
}

/** Detent click — one step of a seek or volume drag. */
export function tick() {
  quietly(Haptics.selectionAsync());
}

export function press() {
  quietly(Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light));
}

export function thud() {
  quietly(Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Medium));
}

export function fail() {
  quietly(Haptics.notificationAsync(Haptics.NotificationFeedbackType.Error));
}
