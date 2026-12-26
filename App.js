import { useCallback, useRef } from 'react';
import { Linking, StyleSheet } from 'react-native';
import { StatusBar } from 'expo-status-bar';
import { SafeAreaProvider, SafeAreaView } from 'react-native-safe-area-context';
import { WebView } from 'react-native-webview';
import * as FileSystem from 'expo-file-system/legacy';
import * as MediaLibrary from 'expo-media-library';
import html from './html';

// getUserMedia needs a secure origin, and the photo roll is stored against it: don't change it.
const ORIGIN = 'https://localhost';

async function saveToPhotos(base64) {
  const perm = await MediaLibrary.requestPermissionsAsync(true);
  if (!perm.granted) throw new Error('denied');
  const uri = `${FileSystem.cacheDirectory}clearshot-${Date.now()}.jpg`;
  await FileSystem.writeAsStringAsync(uri, base64, { encoding: 'base64' });
  try {
    await MediaLibrary.saveToLibraryAsync(uri);
  } finally {
    FileSystem.deleteAsync(uri, { idempotent: true }).catch(() => {});
  }
}

export default function App() {
  const web = useRef(null);

  const onMessage = useCallback(async ({ nativeEvent }) => {
    let msg;
    try { msg = JSON.parse(nativeEvent.data); } catch { return; }
    if (msg.type !== 'save') return;
    let ok = true, why = '';
    try { await saveToPhotos(msg.data); } catch (e) { ok = false; why = e.message; }
    web.current?.injectJavaScript(
      `window.nativeReply(${Number(msg.id)},${ok},${JSON.stringify(why)});true;`
    );
  }, []);

  return (
    <SafeAreaProvider>
      <StatusBar style="light" />
      <SafeAreaView style={styles.fill}>
        <WebView
          ref={web}
          style={styles.fill}
          source={{ html, baseUrl: ORIGIN }}
          originWhitelist={['*']}
          onMessage={onMessage}
          mediaCapturePermissionGrantType="grant"
          mediaPlaybackRequiresUserAction={false}
          allowsInlineMediaPlayback
          allowsAirPlayForMediaPlayback={false}
          domStorageEnabled
          scrollEnabled={false}
          bounces={false}
          overScrollMode="never"
          setBuiltInZoomControls={false}
          contentInsetAdjustmentBehavior="never"
          onContentProcessDidTerminate={() => web.current?.reload()}
          onShouldStartLoadWithRequest={({ url }) => {
            if (url.startsWith(ORIGIN) || url.startsWith('about:') || url.startsWith('blob:') || url.startsWith('data:')) return true;
            Linking.openURL(url).catch(() => {});
            return false;
          }}
        />
      </SafeAreaView>
    </SafeAreaProvider>
  );
}

const styles = StyleSheet.create({ fill: { flex: 1, backgroundColor: '#161315' } });
