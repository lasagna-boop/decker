import React from 'react';
import Svg, { Path, Rect } from 'react-native-svg';

type IconProps = { size?: number; color: string };

export function PlayPauseIcon({ size = 44, color }: IconProps) {
  return (
    <Svg width={size} height={size} viewBox="0 0 48 48">
      <Path d="M9 12.5v23a1.5 1.5 0 0 0 2.3 1.27l17.6-11.5a1.5 1.5 0 0 0 0-2.54L11.3 11.23A1.5 1.5 0 0 0 9 12.5Z" fill={color} />
      <Rect x={32} y={12} width={4} height={24} rx={1.5} fill={color} />
      <Rect x={39} y={12} width={4} height={24} rx={1.5} fill={color} />
    </Svg>
  );
}

export function SeekIcon({ size = 30, color, direction }: IconProps & { direction: -1 | 1 }) {
  const flip = direction < 0 ? 'translate(32 0) scale(-1 1)' : undefined;
  return (
    <Svg width={size} height={size} viewBox="0 0 32 32">
      <Path
        d="M4 9.2v13.6a1 1 0 0 0 1.55.83L15 17.3V22.8a1 1 0 0 0 1.55.83l10.1-6.8a1 1 0 0 0 0-1.66l-10.1-6.8A1 1 0 0 0 15 9.2v5.5L5.55 8.37A1 1 0 0 0 4 9.2Z"
        fill={color}
        transform={flip}
      />
    </Svg>
  );
}

function Speaker({ color }: { color: string }) {
  return <Path d="M4 12.5h4.2L14 7.6v16.8l-5.8-4.9H4a1 1 0 0 1-1-1v-5a1 1 0 0 1 1-1Z" fill={color} />;
}

export function VolumeIcon({
  size = 28,
  color,
  kind,
}: IconProps & { kind: 'down' | 'up' | 'mute' }) {
  return (
    <Svg width={size} height={size} viewBox="0 0 32 32">
      <Speaker color={color} />
      {kind === 'up' ? (
        <Path d="M19 16h9M23.5 11.5v9" stroke={color} strokeWidth={2.4} strokeLinecap="round" />
      ) : kind === 'down' ? (
        <Path d="M19 16h9" stroke={color} strokeWidth={2.4} strokeLinecap="round" />
      ) : (
        <Path d="M19.5 12l7 8M26.5 12l-7 8" stroke={color} strokeWidth={2.4} strokeLinecap="round" />
      )}
    </Svg>
  );
}
