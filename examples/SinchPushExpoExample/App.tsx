import SinchPush, {
  SinchUnsubscribeError,
  type DeviceToken,
  type SignedIdentity,
  type SinchPushMessage,
} from '@sinch/react-native-sinch-push';
import Constants from 'expo-constants';
import { StatusBar } from 'expo-status-bar';
import { useEffect, useState } from 'react';
import { Button, Platform, ScrollView, StyleSheet, Text, TextInput, View } from 'react-native';

// Set in app.config.ts.
const config = Constants.expoConfig?.extra?.sinch as {
  appGroup: string;
  projectID: string;
  clientID: string;
  iosConfigID: string;
  androidConfigID: string;
  env: 'eu1' | 'us1';
  signedUserIdUrl: string;
};

// At app start, outside any screen: iOS may launch the app in the background for a push.
const initialized = SinchPush.initialize({
  projectID: config.projectID,
  clientID: config.clientID,
  configID: Platform.OS === 'ios' ? config.iosConfigID : config.androidConfigID,
  env: config.env,
  ios: { appGroup: config.appGroup },
});

// The signature comes from your backend. The client secret never goes into the app.
// POST {"userId": "..."} -> {"signedUserId": "<hex HMAC-SHA512>"}
async function signIdentity(userID: string): Promise<SignedIdentity> {
  if (!config.signedUserIdUrl) {
    throw new Error('Set SINCH_SIGNED_USER_ID_URL in .env');
  }
  // Add your own authentication to this request.
  const response = await fetch(config.signedUserIdUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ userId: userID }),
  });
  if (!response.ok) {
    throw new Error(`Signing endpoint answered HTTP ${response.status}`);
  }
  const { signedUserId } = await response.json();
  if (typeof signedUserId !== 'string' || !signedUserId) {
    throw new Error('Signing endpoint did not return signedUserId');
  }
  return { userID, signedUserID: signedUserId };
}

export default function App() {
  const [userID, setUserID] = useState('user-1234');
  const [status, setStatus] = useState('Initializing');
  const [busy, setBusy] = useState(true);
  const [token, setToken] = useState<DeviceToken | null>(null);
  const [push, setPush] = useState<SinchPushMessage | null>(null);

  const run = async (done: string, action: () => Promise<void>) => {
    setBusy(true);
    try {
      await action();
      setStatus(done);
    } catch (error) {
      setStatus(
        error instanceof SinchUnsubscribeError
          ? 'Signed out on this device. The SDK will retry the server request.'
          : error instanceof Error
            ? error.message
            : String(error),
      );
    } finally {
      setBusy(false);
    }
  };

  useEffect(() => {
    const tokenSub = SinchPush.onTokenReceiveHandler(setToken);
    const pushSub = SinchPush.onPushReceiveHandler(setPush);
    run('Initialized', async () => {
      await initialized;
      const current = await SinchPush.getDeviceToken();
      if (current) setToken(current);
    });
    return () => {
      tokenSub.remove();
      pushSub.remove();
    };
  }, []);

  return (
    <ScrollView contentContainerStyle={styles.content} keyboardShouldPersistTaps="handled">
      <StatusBar style="auto" />
      <Text style={styles.title}>Sinch Push</Text>
      <Text>Status: {status}</Text>

      <TextInput
        style={styles.input}
        value={userID}
        onChangeText={setUserID}
        autoCapitalize="none"
        autoCorrect={false}
        placeholder="User id"
      />
      <View style={styles.buttons}>
        <Button
          title="Set identity"
          disabled={busy || !userID}
          onPress={() =>
            run('Identity set', async () => SinchPush.setIdentity(await signIdentity(userID)))
          }
        />
        <Button
          title="Remove identity"
          disabled={busy || !userID}
          onPress={() =>
            run('Identity removed', async () => SinchPush.removeIdentity(await signIdentity(userID)))
          }
        />
      </View>

      <Text style={styles.heading}>Device token</Text>
      <Text selectable>{token ? `${token.type}: ${token.token}` : 'None yet'}</Text>

      <Text style={styles.heading}>Last push</Text>
      <Text selectable>{push ? JSON.stringify(push, null, 2) : 'None yet'}</Text>
    </ScrollView>
  );
}

const styles = StyleSheet.create({
  content: { padding: 20, paddingTop: Constants.statusBarHeight + 20, gap: 12 },
  title: { fontSize: 24, fontWeight: '600' },
  heading: { fontWeight: '600', marginTop: 8 },
  input: { borderWidth: 1, borderColor: '#999', borderRadius: 8, padding: 10 },
  buttons: { flexDirection: 'row', justifyContent: 'space-around' },
});
