import { createContext, useCallback, useContext, useEffect, useRef, useState } from 'react';
import {
  ActivityIndicator, Alert, Animated, AppState, FlatList, Image, Linking, Modal,
  PanResponder, Pressable, Share, StyleSheet, Text, View, useWindowDimensions,
} from 'react-native';
import { requireNativeModule, requireNativeView } from 'expo';
import { StatusBar } from 'expo-status-bar';
import { SafeAreaProvider, SafeAreaView } from 'react-native-safe-area-context';
import * as FileSystem from 'expo-file-system/legacy';
import * as ImagePicker from 'expo-image-picker';
import * as MediaLibrary from 'expo-media-library';

const Camera = requireNativeView('ClearshotCamera');
const Native = requireNativeModule('ClearshotCamera');

const DAY = { BG: '#161315', INK: '#f7f2ef', DIM: '#b9aeb0', LINE: '#3b3337', HOT: '#ff5470', CHIP: '#161315bb' };
// Black and deep red: keeps your eyes used to the dark.
const DARK = { BG: '#000000', INK: '#c8382f', DIM: '#8f2a24', LINE: '#2a0c0a', HOT: '#ff4a3d', CHIP: '#000000bb' };
const ROLL = FileSystem.documentDirectory + 'clearshot/';
const DECADE = 190; // dial width of a 10x change
const LOW = Math.log10(0.5), HIGH = 2, STEP = 0.05;
const TICKS = Array.from({ length: Math.round((HIGH - LOW) / STEP) + 1 }, (_, i) => i);
const label = (z) => (z < 9.95 ? String(Math.round(z * 10) / 10) : String(Math.round(z)));
const clamp = (v, a, b) => Math.min(b, Math.max(a, v));

async function loadRoll() {
  try {
    const names = await FileSystem.readDirectoryAsync(ROLL);
    return names.filter((n) => n.endsWith('_clean.jpg')).sort().reverse().map((n) => {
      const name = n.replace('_clean.jpg', '');
      return { name, uri: ROLL + n, before: ROLL + name + '_before.jpg', zoom: Number(name.split('_')[1]) / 10 };
    });
  } catch { return []; }
}

async function saveToPhotos(uri) {
  const p = await MediaLibrary.requestPermissionsAsync(true);
  if (!p.granted) throw new Error('denied');
  await MediaLibrary.saveToLibraryAsync(uri);
}

function Btn({ title, on, ...rest }) {
  const { c, s } = useContext(Look);
  return (
    <Pressable accessibilityRole="button" accessibilityLabel={title} accessibilityState={{ selected: !!on }} hitSlop={4}
      style={({ pressed }) => [s.btn, on && s.btnOn, pressed && { opacity: 0.6 }]} {...rest}>
      <Text style={[s.btnText, on && { color: c.BG }]}>{title}</Text>
    </Pressable>
  );
}

function Dial({ zoom, x, low, onZoom }) {
  const { s } = useContext(Look);
  const start = useRef(0), live = useRef({});
  live.current = { zoom, low, onZoom };
  const pan = useRef(PanResponder.create({
    onStartShouldSetPanResponder: () => true,
    onMoveShouldSetPanResponder: () => true,
    onPanResponderTerminationRequest: () => false,
    onPanResponderGrant: () => { start.current = Math.log10(live.current.zoom.current); },
    onPanResponderMove: (_, g) => {
      const { low: l, onZoom: go } = live.current;
      go(10 ** clamp(start.current - g.dx / DECADE, Math.log10(l), HIGH), false);
    },
  })).current;
  return (
    <View style={s.dial} {...pan.panHandlers} accessible accessibilityRole="adjustable" accessibilityLabel="Zoom"
      accessibilityActions={[{ name: 'increment' }, { name: 'decrement' }]}
      onAccessibilityAction={(e) => onZoom(clamp(zoom.current * (e.nativeEvent.actionName === 'increment' ? 1.25 : 0.8), low, 100), true)}>
      <Animated.View pointerEvents="none" style={[s.ticks, { transform: [{ translateX: x }] }]}>
        {TICKS.map((i) => {
          const at = LOW + i * STEP;
          return <View key={i} style={[s.tick, { left: (at - LOW) * DECADE, height: i % 6 === 0 ? 22 : 11, opacity: i % 6 === 0 ? 0.95 : 0.45 }]} />;
        })}
      </Animated.View>
      <View pointerEvents="none" style={s.needle} />
    </View>
  );
}

function Roll({ shots, open, onClose, onDelete }) {
  const { c, s } = useContext(Look);
  const [at, setAt] = useState(0), [before, setBefore] = useState(false);
  const shot = shots[Math.min(at, shots.length - 1)];
  useEffect(() => { if (open) { setAt(0); setBefore(false); } }, [open]);
  useEffect(() => { if (open && !shot) onClose(); }, [open, shot, onClose]);
  const remove = () => Alert.alert('Delete this photo?', 'It will be removed from Clearshot. Any copy in Photos stays there.', [
    { text: 'Cancel', style: 'cancel' }, { text: 'Delete', style: 'destructive', onPress: () => onDelete(shot) }]);
  return (
    <Modal visible={open} animationType="slide" onRequestClose={onClose}>
      <SafeAreaProvider><SafeAreaView style={s.fill}>
        <View style={s.top}><Btn title="Back to camera" onPress={onClose} /><View style={{ flex: 1 }} />
          <Btn title="Share" onPress={() => shot && Share.share({ url: shot.uri }).catch(() => {})} /><Btn title="Delete" onPress={remove} /></View>
        {shot && <Image source={{ uri: before ? shot.before : shot.uri }} style={s.big} resizeMode="contain" accessibilityLabel={before ? 'Photo before clean-up' : 'Cleaned photo'} />}
        <View style={s.reviewRow}>
          <Text style={s.note}>{shot ? `${label(shot.zoom)}× zoom` : ''}</Text>
          <Btn title={before ? 'Showing before' : 'Show before'} on={before} onPress={() => setBefore(!before)} />
        </View>
        <FlatList horizontal data={shots} keyExtractor={(q) => q.name} style={s.strip} contentContainerStyle={{ gap: 6, paddingHorizontal: 16 }}
          initialNumToRender={8} windowSize={3} showsHorizontalScrollIndicator={false}
          renderItem={({ item, index }) => (
            <Pressable accessibilityLabel={`Photo ${index + 1}`} onPress={() => { setAt(index); setBefore(false); }}>
              <Image source={{ uri: item.before }} style={[s.thumb, index === at && { borderColor: c.HOT }]} />
            </Pressable>)} />
      </SafeAreaView></SafeAreaProvider>
    </Modal>
  );
}

export default function App() {
  const cam = useRef(null), zoom = useRef(1), toastTimer = useRef(null), countTimer = useRef(null);
  const x = useRef(new Animated.Value(-(0 - LOW) * DECADE)).current;
  const { width } = useWindowDimensions();
  const [area, setArea] = useState(null);
  const [shown, setShown] = useState(1);
  const [info, setInfo] = useState({ minZoom: 1, lenses: [1], torch: false });
  const [state, setState] = useState('cleaning');
  const [toast, setToast] = useState('');
  const [problem, setProblem] = useState('');
  const [facing, setFacing] = useState('back');
  const [torch, setTorch] = useState(false);
  const [far, setFar] = useState(false);
  const [night, setNight] = useState('off');
  const [dim, setDim] = useState(false);
  const [timer, setTimer] = useState(false);
  const [count, setCount] = useState(0);
  const [raw, setRaw] = useState(false);
  const [busy, setBusy] = useState(0);
  const [shots, setShots] = useState([]);
  const [open, setOpen] = useState(false);
  const [front, setFront] = useState(true);

  const dark = night !== 'off', look = dark ? LOOKS.dark : LOOKS.day, { c, s } = look;
  const say = useCallback((t) => { setToast(t); clearTimeout(toastTimer.current); toastTimer.current = setTimeout(() => setToast(''), 2500); }, []);
  useEffect(() => {
    loadRoll().then(setShots);
    const sub = AppState.addEventListener('change', (v) => setFront(v !== 'background'));
    return () => { sub.remove(); clearTimeout(toastTimer.current); clearInterval(countTimer.current); };
  }, []);

  const place = useCallback((z) => { zoom.current = z; x.setValue(-(Math.log10(z) - LOW) * DECADE); setShown(z); }, [x]);
  const go = useCallback((z, smooth) => { place(z); cam.current?.setZoom(z, smooth)?.catch?.(() => {}); }, [place]);

  const keep = useCallback(async (shot) => {
    setShots((v) => [shot, ...v]);
    try { await saveToPhotos(shot.uri); say('Saved to Photos'); }
    catch (e) { say(e.message === 'denied' ? 'Allow Photos access in Settings to save shots' : 'Kept in Clearshot, but not saved to Photos'); }
  }, [say]);

  const snap = () => { setBusy((n) => n + 1); cam.current?.capture()?.catch?.(() => setBusy((n) => Math.max(0, n - 1))); };
  const shutter = () => {
    if (count) { clearInterval(countTimer.current); setCount(0); return; }
    if (!timer) { snap(); return; }
    let n = 3; setCount(n);
    countTimer.current = setInterval(() => { n -= 1; setCount(n); if (!n) { clearInterval(countTimer.current); snap(); } }, 1000);
  };
  const pickPhoto = async () => {
    const r = await ImagePicker.launchImageLibraryAsync({ mediaTypes: ['images'], quality: 1 });
    if (r.canceled) return;
    setBusy((n) => n + 1);
    try { await keep(await Native.cleanPhoto(r.assets[0].uri)); } catch { say("That photo couldn't be cleaned"); }
    setBusy((n) => Math.max(0, n - 1));
  };
  const remove = (shot) => {
    setShots((v) => v.filter((q) => q.name !== shot.name));
    for (const u of [shot.uri, shot.before]) FileSystem.deleteAsync(u, { idempotent: true }).catch(() => {});
  };
  const fail = ({ nativeEvent: { reason } }) => {
    if (reason === 'skip') setBusy((n) => Math.max(0, n - 1));
    else if (reason === 'shot') { setBusy((n) => Math.max(0, n - 1)); say("That shot didn't work. Try again."); } else setProblem(reason);
  };

  const tele = info.lenses.filter((l) => l > 1);
  const stops = [...new Set([info.minZoom, 1, 2, ...tele, 10, 30, 100])].filter((v) => v >= info.minZoom).sort((a, b) => a - b);
  const box = area && (area.width * 4 / 3 <= area.height ? { width: area.width, height: area.width * 4 / 3 } : { width: area.height * 0.75, height: area.height });
  const status = toast || (raw ? 'Before clean-up' : busy ? (dark ? 'Hold still, saving' : dim ? 'Low light: hold still' : shown >= 6 ? 'Hold still, picking the sharpest' : 'Finishing photo') : state === 'shaky' ? 'Hold a little steadier' : state === 'lidar' ? 'LiDAR' : dark ? (state === 'clean' ? 'Night vision ready' : 'Gathering light') : dim ? 'Low light' : state === 'clean' ? 'Clean' : 'Cleaning');

  return (
    <Look.Provider value={look}><SafeAreaProvider><StatusBar style="light" hidden={dark} /><SafeAreaView style={s.fill}>
      <View style={s.top}><Text style={s.title}>Clearshot</Text>
        {info.torch && <Btn title="Light" on={torch} onPress={() => setTorch(!torch)} />}
        <Btn title="Night" on={dark} onPress={() => { setNight(dark ? 'off' : 'colour'); setTorch(false); if (!dark) say('Night vision: hold still to gather light'); }} />
        {facing === 'back' && !dark && <Btn title="Far" on={far} onPress={() => { setFar(!far); say(far ? 'Far mode off' : 'Far mode: for buildings and views'); }} />}
        <Btn title="Timer" on={timer} onPress={() => { setTimer(!timer); say(timer ? 'Timer off' : '3 second timer on'); }} />
        <Btn title="Flip" onPress={() => { setTorch(false); setFar(false); if (night === 'lidar') setNight('colour'); setFacing(facing === 'back' ? 'front' : 'back'); }} />
      </View>

      <View style={s.stage} onLayout={(e) => setArea(e.nativeEvent.layout)}>
        {box && <View style={[s.frame, box]}>
          <Camera ref={cam} style={StyleSheet.absoluteFill} facing={facing} torch={torch} distance={far && !dark} night={night} raw={raw} active={front && !open}
            onReady={({ nativeEvent }) => { setInfo(nativeEvent); setProblem(''); }}
            onZoom={({ nativeEvent }) => place(nativeEvent.zoom)}
            onStatus={({ nativeEvent }) => { setState(nativeEvent.state); setDim(!!nativeEvent.dim); }}
            onPhoto={({ nativeEvent }) => { setBusy((n) => Math.max(0, n - 1)); keep(nativeEvent); }}
            onFail={fail} />
          <View pointerEvents="none" style={s.chip} accessibilityLiveRegion="polite"><Text style={s.chipText}>{status}</Text></View>
          {!!count && <View pointerEvents="none" style={s.count}><Text style={s.countText}>{count}</Text></View>}
          {!!problem && <View style={s.problem}>
            <Text style={s.problemText}>{problem === 'denied' ? 'Clearshot needs the camera. Turn it on in Settings, then come back.' : "The camera couldn't start. Close other camera apps and reopen Clearshot."}</Text>
            {problem === 'denied' && <Btn title="Open Settings" on onPress={() => Linking.openSettings()} />}
          </View>}
        </View>}
      </View>

      {dark && <View style={s.modes}>
        {[['colour', 'Colour'], ['green', 'Green'], ...(info.lidar && facing === 'back' ? [['lidar', 'LiDAR']] : [])].map(([k, t]) =>
          <Btn key={k} title={t} on={night === k} onPress={() => { setNight(k); if (k === 'lidar') say('LiDAR sees shapes up to about 5 metres away'); }} />)}
      </View>}
      <Text style={s.zoom}>{label(shown)}×</Text>
      <Dial zoom={zoom} x={x} low={info.minZoom} onZoom={go} />
      <View style={s.stops}>{stops.map((v) => {
        const on = Math.abs(v / shown - 1) < 0.03;
        return <Pressable key={v} accessibilityRole="button" accessibilityLabel={`${label(v)} times zoom`} style={s.stop} onPress={() => go(v, true)}>
          <Text style={[s.stopText, on && { color: c.HOT }]}>{label(v)}×</Text></Pressable>;
      })}</View>

      <View style={[s.bar, { maxWidth: Math.min(width, 520) }]}>
        <View style={s.side}>
          <Pressable accessibilityRole="button" accessibilityLabel="Your photos" onPress={() => (shots.length ? setOpen(true) : say('No photos yet'))}>
            {shots[0] ? <Image source={{ uri: shots[0].before }} style={s.roll} /> : <View style={s.roll} />}
            {!!busy && <ActivityIndicator color={c.INK} style={StyleSheet.absoluteFill} />}
          </Pressable>
          <Btn title="Import" onPress={pickPhoto} />
        </View>
        <Pressable accessibilityRole="button" accessibilityLabel="Take photo" onPress={shutter} style={({ pressed }) => [s.shutter, pressed && { transform: [{ scale: 0.93 }] }]}>
          <View style={s.shutterIn} />
        </Pressable>
        <View style={[s.side, { justifyContent: 'flex-end' }]}>
          <Pressable accessibilityRole="button" accessibilityLabel="Hold to see the picture before clean-up" onPressIn={() => setRaw(true)} onPressOut={() => setRaw(false)} style={[s.hold, raw && { backgroundColor: c.HOT, borderColor: c.HOT }]}>
            <Text style={[s.btnText, raw && { color: c.BG }]}>Before</Text>
          </Pressable>
        </View>
      </View>
      <Roll shots={shots} open={open} onClose={() => setOpen(false)} onDelete={remove} />
    </SafeAreaView></SafeAreaProvider></Look.Provider>
  );
}

const make = ({ BG, INK, DIM, LINE, HOT, CHIP }) => StyleSheet.create({
  fill: { flex: 1, backgroundColor: BG },
  top: { flexDirection: 'row', alignItems: 'center', paddingHorizontal: 12, height: 50 },
  title: { color: INK, fontSize: 19, fontWeight: '700', flex: 1, paddingLeft: 4 },
  btn: { minHeight: 40, paddingHorizontal: 10, borderRadius: 20, justifyContent: 'center' },
  btnOn: { backgroundColor: INK },
  btnText: { color: INK, fontSize: 15, fontWeight: '600' },
  stage: { flex: 1, alignItems: 'center', justifyContent: 'center' },
  frame: { borderRadius: 14, overflow: 'hidden', backgroundColor: '#000' },
  chip: { position: 'absolute', top: 12, alignSelf: 'center', backgroundColor: CHIP, paddingHorizontal: 12, paddingVertical: 6, borderRadius: 16, maxWidth: '90%' },
  chipText: { color: INK, fontSize: 14, fontWeight: '600' },
  count: { ...StyleSheet.absoluteFillObject, alignItems: 'center', justifyContent: 'center' },
  countText: { color: INK, fontSize: 120, fontWeight: '700' },
  problem: { ...StyleSheet.absoluteFillObject, backgroundColor: BG, alignItems: 'center', justifyContent: 'center', padding: 32, gap: 16 },
  problemText: { color: INK, fontSize: 17, textAlign: 'center' },
  modes: { flexDirection: 'row', justifyContent: 'center', gap: 6, marginTop: 6 },
  zoom: { color: INK, fontSize: 24, fontWeight: '700', textAlign: 'center', marginTop: 8, fontVariant: ['tabular-nums'] },
  dial: { height: 44, overflow: 'hidden' },
  ticks: { position: 'absolute', left: '50%', top: 0, bottom: 0 },
  tick: { position: 'absolute', bottom: 8, width: 1.5, backgroundColor: INK, marginLeft: -0.75 },
  needle: { position: 'absolute', left: '50%', marginLeft: -1.5, width: 3, top: 6, bottom: 4, backgroundColor: HOT, borderRadius: 2 },
  stops: { flexDirection: 'row', paddingHorizontal: 10 },
  stop: { flex: 1, minHeight: 40, alignItems: 'center', justifyContent: 'center' },
  stopText: { color: DIM, fontSize: 14, fontWeight: '600' },
  bar: { flexDirection: 'row', alignItems: 'center', paddingHorizontal: 18, paddingTop: 4, paddingBottom: 12, width: '100%', alignSelf: 'center' },
  side: { flex: 1, flexDirection: 'row', alignItems: 'center' },
  roll: { width: 50, height: 50, borderRadius: 10, backgroundColor: LINE },
  shutter: { width: 76, height: 76, borderRadius: 38, borderWidth: 4, borderColor: INK, padding: 4 },
  shutterIn: { flex: 1, borderRadius: 32, backgroundColor: INK },
  hold: { minHeight: 44, paddingHorizontal: 16, borderRadius: 22, borderWidth: 1, borderColor: DIM, justifyContent: 'center' },
  big: { flex: 1, marginHorizontal: 8 },
  reviewRow: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', paddingHorizontal: 16, paddingVertical: 8 },
  note: { color: DIM, fontSize: 15 },
  strip: { flexGrow: 0, marginBottom: 12 },
  thumb: { width: 54, height: 54, borderRadius: 8, borderWidth: 2, borderColor: 'transparent' },
});

const LOOKS = { day: { c: DAY, s: make(DAY) }, dark: { c: DARK, s: make(DARK) } };
const Look = createContext(LOOKS.day);
