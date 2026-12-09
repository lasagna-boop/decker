import { requireOptionalNativeModule } from 'expo';

type NativeLiveActivity = {
  isSupported(): boolean;
  start(macName: string, host: string, app: string): Promise<void>;
  update(app: string, connected: boolean): Promise<void>;
  end(): Promise<void>;
};

// Absent in Expo Go and on Android; every call below then becomes a no-op.
const native = requireOptionalNativeModule<NativeLiveActivity>('DeckerLiveActivity');

function quietly(p: Promise<void> | undefined) {
  p?.catch(() => {});
}

export const LockScreenRemote = {
  available(): boolean {
    try {
      return native?.isSupported() ?? false;
    } catch {
      return false;
    }
  },
  start(macName: string, host: string, app: string) {
    if (this.available()) quietly(native?.start(macName, host, app));
  },
  update(app: string, connected: boolean) {
    quietly(native?.update(app, connected));
  },
  end() {
    quietly(native?.end());
  },
};
