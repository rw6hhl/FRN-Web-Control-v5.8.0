const express = require('express');
const fs = require('fs').promises;
const { exec, execSync, spawn } = require('child_process');
const os = require('os');
const path = require('path');
const WebSocket = require('ws');
const http = require('http');
const fsSync = require('fs');

const app = express();
const server = http.createServer(app);
const wss = new WebSocket.Server({ server, path: '/ws' });

app.use(express.json());
app.use(express.static('public'));

let cfg;
try {
    cfg = JSON.parse(fsSync.readFileSync('/home/pi/frn-web/data/frn_path.json', 'utf8'));
} catch(e) {
    cfg = { frn_dir: '/home/pi/AFRNClient', frn_binary: '/home/pi/AFRNClient/AFRNClient', frn_config: '/home/pi/AFRNClient/frnconsole.cfg.unix' };
}

const FRN_DIR = cfg.frn_dir;
const FRN_CONFIG = cfg.frn_config;
const FRN_LOG = path.join(FRN_DIR, 'frnclient.log');
const FRN_BINARY = cfg.frn_binary;
const GPIO_CONFIG = '/home/pi/frn-web/data/gpio_config.json';
const GPIO_STATE = '/tmp/rx_gpio_state';
const PORT = 3000;
const VERSION = '5.8.0';

let gpioMonitor = null;

function readConfigParams() {
    try {
        const content = fsSync.readFileSync(FRN_CONFIG, 'utf8');
        const lines = content.split('\n');
        let email = 'не указан', callsign = 'не указан', city = 'не указан', frequency = 'не указана';
        for (const line of lines) {
            if (line.startsWith('EMailAddress=')) email = line.substring(13).trim();
            if (line.startsWith('Callsign=')) callsign = line.substring(9).trim();
            if (line.startsWith('City=')) city = line.substring(5).trim();
            if (line.startsWith('BandChannel=')) frequency = line.substring(12).trim();
        }
        return { email, callsign, city, frequency };
    } catch(e) { return { email: 'ошибка', callsign: 'ошибка', city: 'ошибка', frequency: 'ошибка' }; }
}

function readGpioConfig() {
    try { return JSON.parse(fsSync.readFileSync(GPIO_CONFIG, 'utf8')); }
    catch(e) { return { rx_gpio2_duration: 0.5, gpio_input_pin: 13, gpio_input_active_level: 0, gpio_input_inactive_level: 1, gpio_process_pin: 14, gpio_output_pin: 2, output_active_level: 1, output_inactive_level: 0 }; }
}

function writeGpioConfig(config) {
    try { config.last_update = new Date().toISOString(); fsSync.writeFileSync(GPIO_CONFIG, JSON.stringify(config, null, 2)); return true; }
    catch(e) { return false; }
}

function readRxGpioState() {
    try {
        if (fsSync.existsSync(GPIO_STATE)) {
            const content = fsSync.readFileSync(GPIO_STATE, 'utf8').trim();
            const parts = content.split(' ');
            if (parts.length >= 1) {
                const state = parseInt(parts[0]);
                const duration = parts.length >= 2 ? parseFloat(parts[1]) : 0;
                return { active: state === 0, processing: state === 2, duration: duration, timestamp: Date.now() };
            }
        }
    } catch(e) {}
    return { active: false, processing: false, duration: 0, timestamp: Date.now() };
}

function startGpioMonitor() {
    if (gpioMonitor) gpioMonitor.kill();
    if (!fsSync.existsSync('/usr/local/bin/rx_gpio_monitor')) return;
    gpioMonitor = spawn('/usr/local/bin/rx_gpio_monitor', [], { stdio: 'ignore' });
    gpioMonitor.on('error', () => setTimeout(startGpioMonitor, 10000));
    gpioMonitor.on('exit', (code) => { gpioMonitor = null; if (code !== 0) setTimeout(startGpioMonitor, 5000); });
}

function stopGpioMonitor() { if (gpioMonitor) { gpioMonitor.kill(); gpioMonitor = null; } }

const info = readConfigParams();
const gpioCfg = readGpioConfig();

console.log('\n' + '='.repeat(60));
console.log('FRN WEB CONTROL v' + VERSION);
console.log('For RW6HHL 2026');
console.log('Вход GPIO13: активный ' + (gpioCfg.gpio_input_active_level === 0 ? 'LOW' : 'HIGH'));
console.log('Задержка: ' + gpioCfg.rx_gpio2_duration + ' сек');
console.log('Выход GPIO14: активный ' + (gpioCfg.output_active_level === 0 ? 'LOW' : 'HIGH'));
console.log('='.repeat(60));
console.log('Линк: ' + info.email);
console.log('Позывной: ' + info.callsign);
console.log('Город: ' + info.city);
console.log('Частота: ' + info.frequency);
console.log('='.repeat(60) + '\n');

wss.on('connection', (ws) => {
    try { ws.send(execSync(`tail -30 ${FRN_LOG} 2>/dev/null || echo ""`).toString()); } catch(e) {}
    ws.send(JSON.stringify({ type: 'gpio', state: readRxGpioState() }));
    const interval = setInterval(() => {
        exec(`tail -1 ${FRN_LOG} 2>/dev/null`, (err, stdout) => { if (!err && stdout && stdout.trim()) ws.send(stdout); });
        ws.send(JSON.stringify({ type: 'gpio', state: readRxGpioState() }));
    }, 2000);
    ws.on('close', () => clearInterval(interval));
});

function getLocalIP() {
    const nets = os.networkInterfaces();
    for (const name of Object.keys(nets)) {
        for (const net of nets[name]) {
            if (net.family === 'IPv4' && !net.internal) return net.address;
        }
    }
    return '127.0.0.1';
}

app.get('/api/status', (req, res) => res.json({ status: 'ok', version: VERSION }));
app.get('/api/link-info', (req, res) => res.json(readConfigParams()));
app.get('/api/gpio/config', (req, res) => res.json(readGpioConfig()));
app.get('/api/gpio/state', (req, res) => res.json(readRxGpioState()));

app.post('/api/gpio/config', (req, res) => {
    const { rx_gpio2_duration } = req.body;
    if (rx_gpio2_duration === undefined || rx_gpio2_duration < 0 || rx_gpio2_duration > 2.0) {
        return res.status(400).json({ error: 'Длительность от 0 до 2 секунд' });
    }
    const config = readGpioConfig();
    config.rx_gpio2_duration = parseFloat(rx_gpio2_duration);
    if (writeGpioConfig(config)) {
        stopGpioMonitor();
        setTimeout(startGpioMonitor, 500);
        res.json({ success: true, config });
    } else { res.status(500).json({ error: 'Ошибка сохранения' }); }
});

app.get('/api/config', async (req, res) => {
    try {
        const config = await fs.readFile(FRN_CONFIG, 'utf8');
        const lines = config.split('\n');
        let server = 'frn.hamcom.ru', port = '9010', network = 'Regions';
        for (const line of lines) {
            if (line.startsWith('ServerAddress=')) server = line.split('=')[1].trim();
            if (line.startsWith('ServerPort=')) port = line.split('=')[1].trim();
            if (line.startsWith('Network=')) network = line.split('=')[1].trim();
        }
        const info = readConfigParams();
        res.json({ server, port, network, callsign: info.callsign, city: info.city, frequency: info.frequency, email: info.email });
    } catch(e) {
        const info = readConfigParams();
        res.json({ server: 'frn.hamcom.ru', port: '9010', network: 'Regions', callsign: info.callsign, city: info.city, frequency: info.frequency, email: info.email });
    }
});

app.post('/api/config', async (req, res) => {
    const { server, port, network } = req.body;
    try {
        let config = await fs.readFile(FRN_CONFIG, 'utf8');
        let lines = config.split('\n');
        let foundServer = false, foundPort = false, foundNetwork = false;
        lines = lines.map(line => {
            if (line.startsWith('ServerAddress=')) { foundServer = true; return `ServerAddress=${server}`; }
            if (line.startsWith('ServerPort=')) { foundPort = true; return `ServerPort=${port}`; }
            if (line.startsWith('Network=')) { foundNetwork = true; return `Network=${network}`; }
            return line;
        });
        if (!foundServer) lines.push(`ServerAddress=${server}`);
        if (!foundPort) lines.push(`ServerPort=${port}`);
        if (!foundNetwork) lines.push(`Network=${network}`);
        await fs.writeFile(FRN_CONFIG, lines.join('\n'));
        res.json({ success: true });
    } catch(e) { res.status(500).json({ error: e.message }); }
});

app.post('/api/frn/:action', (req, res) => {
    const action = req.params.action;
    const run = (cmd, okStatus) => exec(`sudo -n /usr/bin/systemctl ${cmd} frnlink.service`, (err) => {
        if (err) return res.status(500).json({ status: 'error', error: err.message });
        res.json({ status: okStatus });
    });
    if (action === 'status') {
        exec('systemctl is-active frnlink.service', (err, stdout) => res.json({ running: stdout.trim() === 'active' }));
    } else if (action === 'start') {
        run('start', 'started');
    } else if (action === 'stop') {
        run('stop', 'stopped');
    } else if (action === 'restart') {
        run('restart', 'restarted');
    } else { res.status(404).json({ error: 'Not found' }); }
});

const AUDIO_CONFIG = '/home/pi/frn-web/data/audio_config.json';

function readAudio(cb) {
    exec('amixer -c 1 sget Speaker; echo ==SEP==; amixer -c 1 sget Mic', (err, stdout) => {
        if (err) return cb(err);
        const parts = stdout.split('==SEP==');
        const mSp = parts[0].match(/Front Left: Playback \d+ \[(\d+)%\]/);
        const mMic = (parts[1] || '').match(/Capture \d+ \[(\d+)%\]/);
        cb(null, {
            speaker: mSp ? parseInt(mSp[1], 10) : null,
            mic: mMic ? parseInt(mMic[1], 10) : null
        });
    });
}

function applyAudio(levels, cb) {
    const cmds = [];
    if (typeof levels.speaker === 'number') cmds.push('amixer -c 1 sset Speaker ' + levels.speaker + '%');
    if (typeof levels.mic === 'number') cmds.push('amixer -c 1 sset Mic cap ' + levels.mic + '%');
    if (!cmds.length) return cb(null);
    exec(cmds.join(' && '), (err) => cb(err));
}

function saveAudioConfig(levels) {
    try {
        let cur = {};
        try { cur = JSON.parse(fsSync.readFileSync(AUDIO_CONFIG, 'utf8')); } catch(e) {}
        const next = {
            speaker: (typeof levels.speaker === 'number') ? levels.speaker : cur.speaker,
            mic: (typeof levels.mic === 'number') ? levels.mic : cur.mic
        };
        fsSync.writeFileSync(AUDIO_CONFIG, JSON.stringify(next, null, 2));
    } catch(e) {}
}

function applySavedAudio() {
    try {
        const saved = JSON.parse(fsSync.readFileSync(AUDIO_CONFIG, 'utf8'));
        applyAudio(saved, () => {});
    } catch(e) {}
}

app.get('/api/audio', (req, res) => {
    readAudio((err, levels) => {
        if (err) return res.status(500).json({ error: err.message });
        res.json(levels);
    });
});

app.post('/api/audio', (req, res) => {
    const body = req.body || {};
    const levels = {};
    if (body.speaker !== undefined) {
        const v = parseInt(body.speaker, 10);
        if (isNaN(v) || v < 0 || v > 100) return res.status(400).json({ error: 'speaker: 0..100' });
        levels.speaker = v;
    }
    if (body.mic !== undefined) {
        const v = parseInt(body.mic, 10);
        if (isNaN(v) || v < 0 || v > 100) return res.status(400).json({ error: 'mic: 0..100' });
        levels.mic = v;
    }
    if (!Object.keys(levels).length) return res.status(400).json({ error: 'no values' });
    applyAudio(levels, (err) => {
        if (err) return res.status(500).json({ error: err.message });
        saveAudioConfig(levels);
        readAudio((err2, actual) => {
            res.json({ success: true, speaker: actual ? actual.speaker : levels.speaker, mic: actual ? actual.mic : levels.mic });
        });
    });
});

app.post('/api/audio/save', (req, res) => {
    readAudio((err, levels) => {
        if (err) return res.status(500).json({ error: err.message });
        if (levels.speaker === null || levels.mic === null) return res.status(500).json({ error: 'не удалось прочитать микшер' });
        try { fsSync.writeFileSync(AUDIO_CONFIG, JSON.stringify({ speaker: levels.speaker, mic: levels.mic }, null, 2)); }
        catch(e) { return res.status(500).json({ error: e.message }); }
        res.json({ success: true, speaker: levels.speaker, mic: levels.mic });
    });
});

const SCHEDULE_CONFIG = '/home/pi/frn-web/data/reboot_schedule.json';

function defaultSchedule() {
    return {
        mode1: { enabled: false, time: '03:00' },
        mode2: { enabled: false, time: '15:00' }
    };
}

function readSchedule() {
    try {
        const s = JSON.parse(fsSync.readFileSync(SCHEDULE_CONFIG, 'utf8'));
        const d = defaultSchedule();
        const ok = (t) => typeof t === 'string' && /^([01]\d|2[0-3]):[0-5]\d$/.test(t);
        return {
            mode1: { enabled: !!(s.mode1 && s.mode1.enabled), time: (s.mode1 && ok(s.mode1.time)) ? s.mode1.time : d.mode1.time },
            mode2: { enabled: !!(s.mode2 && s.mode2.enabled), time: (s.mode2 && ok(s.mode2.time)) ? s.mode2.time : d.mode2.time }
        };
    } catch(e) { return defaultSchedule(); }
}

function writeSchedule(s) {
    fsSync.writeFileSync(SCHEDULE_CONFIG, JSON.stringify(s, null, 2));
}

function mskNow() {
    const parts = new Intl.DateTimeFormat('en-GB', { timeZone: 'Europe/Moscow', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hour12: false }).formatToParts(new Date());
    const o = {};
    for (const p of parts) o[p.type] = p.value;
    return { date: o.year + '-' + o.month + '-' + o.day, time: o.hour + ':' + o.minute };
}

let rebootInProgress = false;
const schedStartedAt = Date.now();
const schedFired = {};

function gracefulReboot(reason) {
    if (rebootInProgress) return;
    rebootInProgress = true;
    console.log('Плавная перезагрузка: ' + reason);
    setTimeout(() => {
        exec('sudo -n /usr/bin/systemctl stop frnlink.service; sleep 3; sudo -n /usr/sbin/reboot', () => {});
    }, 300);
}

function readRtState() {
    try {
        const st = fsSync.statSync(FRN_LOG);
        const len = Math.min(st.size, 65536);
        const fd = fsSync.openSync(FRN_LOG, 'r');
        const buf = Buffer.alloc(len);
        fsSync.readSync(fd, buf, 0, len, st.size - len);
        fsSync.closeSync(fd);
        const lines = buf.toString('utf8').split('\n');
        let rx = false, rxFound = false, tx = false, txFound = false;
        for (let i = lines.length - 1; i >= 0 && (!rxFound || !txFound); i--) {
            const s = lines[i];
            if (!s) continue;
            if (!rxFound) {
                if (s.includes('RX is started')) { rx = true; rxFound = true; }
                else if (s.includes('RX is stopped')) { rx = false; rxFound = true; }
            }
            if (!txFound) {
                if (s.includes('TX is requested')) { tx = true; txFound = true; }
                else if (s.includes('Carrier OFF') || s.includes('TX is stopped')) { tx = false; txFound = true; }
            }
        }
        return { rx: rx, tx: tx };
    } catch(e) { return { rx: false, tx: false, error: e.message }; }
}

app.get('/api/rt', (req, res) => {
    const r = readRtState();
    if (req.query && req.query.raw === '1') return res.json(r);
    if (csBusy) r.rx = true;
    res.json(r);
});

const TX_LIMIT_CONFIG = '/home/pi/frn-web/data/tx_limit.json';
const TX_LIMIT_ALLOWED = [60, 120, 180, 240, 360];

function readTxLimit() {
    try {
        const d = JSON.parse(fsSync.readFileSync(TX_LIMIT_CONFIG, 'utf8'));
        const v = parseInt(d.limit, 10);
        if (TX_LIMIT_ALLOWED.indexOf(v) >= 0) return v;
    } catch(e) {}
    return 180;
}

app.get('/api/tx-limit', (req, res) => res.json({ limit: readTxLimit(), allowed: TX_LIMIT_ALLOWED }));

app.post('/api/tx-limit', (req, res) => {
    const v = parseInt((req.body || {}).limit, 10);
    if (TX_LIMIT_ALLOWED.indexOf(v) < 0) return res.status(400).json({ error: 'limit: одно из 60,120,180,240,360' });
    try { fsSync.writeFileSync(TX_LIMIT_CONFIG, JSON.stringify({ limit: v }, null, 2)); }
    catch(e) { return res.status(500).json({ error: e.message }); }
    res.json({ success: true, limit: v });
});

let rxSince = null;
let txLimitBlockedUntil = 0;

setInterval(() => {
    try {
        const rt = readRtState();
        if (rt.rx) {
            if (!rxSince) rxSince = Date.now();
            const lim = readTxLimit();
            if (Date.now() - rxSince > lim * 1000 && Date.now() > txLimitBlockedUntil) {
                txLimitBlockedUntil = Date.now() + 30000;
                rxSince = null;
                console.log('Ограничение передачи: превышен лимит ' + lim + ' с — перезапуск frnlink.service');
                exec('sudo -n /usr/bin/systemctl restart frnlink.service', () => {});
            }
        } else {
            rxSince = null;
        }
    } catch(e) {}
}, 1000);

const CALLSIGN_CONFIG = '/home/pi/frn-web/data/callsign.json';
const CALLSIGN_WAV = '/home/pi/frn-web/tmp/callsign.wav';
const MORSE = {
    'A':'.-','B':'-...','C':'-.-.','D':'-..','E':'.','F':'..-.','G':'--.','H':'....','I':'..','J':'.---','K':'-.-','L':'.-..','M':'--','N':'-.','O':'---','P':'.--.','Q':'--.-','R':'.-.','S':'...','T':'-','U':'..-','V':'...-','W':'.--','X':'-..-','Y':'-.--','Z':'--..',
    '0':'-----','1':'.----','2':'..---','3':'...--','4':'....-','5':'.....','6':'-....','7':'--...','8':'---..','9':'----.',
    'А':'.-','Б':'-...','В':'.--','Г':'--.','Д':'-..','Е':'.','Ж':'...-','З':'--..','И':'..','Й':'.---','К':'-.-','Л':'.-..','М':'--','Н':'-.','О':'---','П':'.--.','Р':'.-.','С':'...','Т':'-','У':'..-','Ф':'..-.','Х':'....','Ц':'-.-.','Ч':'---.','Ш':'----','Щ':'--.-','Ъ':'--.--','Ы':'-.--','Ь':'-..-','Э':'..-..','Ю':'..--','Я':'.-.-'
};

function buildMorseWav(text, speedZn) {
    const sp = [12, 18, 24, 30, 36].indexOf(parseInt(speedZn, 10)) >= 0 ? parseInt(speedZn, 10) : 18;
    const dot = Math.round(1200 / sp);
    const fs = 48000;
    const freq = 700;
    const amp = 0.85;
    const segs = [];
    const words = String(text || '').trim().toUpperCase().split(/\s+/).filter(w => w.length);
    words.forEach((word, wi) => {
        if (wi > 0) segs.push({ on: false, ms: dot * 7 });
        let firstChar = true;
        for (const ch of word) {
            const code = MORSE[ch];
            if (!code) continue;
            if (!firstChar) segs.push({ on: false, ms: dot * 3 });
            firstChar = false;
            let firstSym = true;
            for (const sym of code) {
                if (!firstSym) segs.push({ on: false, ms: dot });
                firstSym = false;
                segs.push({ on: true, ms: sym === '.' ? dot : dot * 3 });
            }
        }
    });
    const counts = segs.map(s => Math.round(s.ms * fs / 1000));
    const n = counts.reduce((a, c) => a + c, 0);
    const buf = Buffer.alloc(44 + n * 2);
    buf.write('RIFF', 0); buf.writeUInt32LE(36 + n * 2, 4); buf.write('WAVE', 8);
    buf.write('fmt ', 12); buf.writeUInt32LE(16, 16); buf.writeUInt16LE(1, 20); buf.writeUInt16LE(1, 22);
    buf.writeUInt32LE(fs, 24); buf.writeUInt32LE(fs * 2, 28); buf.writeUInt16LE(2, 32); buf.writeUInt16LE(16, 34);
    buf.write('data', 36); buf.writeUInt32LE(n * 2, 40);
    let idx = 0;
    const ramp = Math.round(0.004 * fs);
    for (let si = 0; si < segs.length; si++) {
        const cnt = counts[si];
        for (let i = 0; i < cnt; i++) {
            let v = 0;
            if (segs[si].on) {
                let env = 1;
                if (i < ramp) env = i / ramp;
                else if (i > cnt - 1 - ramp) env = (cnt - 1 - i) / ramp;
                v = Math.round(Math.sin(2 * Math.PI * freq * (idx / fs)) * amp * env * 32767);
            }
            buf.writeInt16LE(v, 44 + idx * 2);
            idx++;
        }
    }
    return buf;
}

let csBusy = false;
let csPending = false;
let csLastSentAt = Date.now();

function readCallsign() {
    try {
        const d = JSON.parse(fsSync.readFileSync(CALLSIGN_CONFIG, 'utf8'));
        const iv = parseInt(d.interval, 10);
        const sp = parseInt(d.speed, 10);
        const vl = parseInt(d.volume, 10);
        return {
            text: (typeof d.text === 'string' && d.text.trim()) ? d.text.trim().slice(0, 40) : 'RY6HAA',
            enabled: !!d.enabled,
            interval: [15, 30, 60].indexOf(iv) >= 0 ? iv : 30,
            speed: [12, 18, 24, 30, 36].indexOf(sp) >= 0 ? sp : 18,
            volume: (vl >= 0 && vl <= 100) ? vl : 100
        };
    } catch(e) { return { text: 'RY6HAA', enabled: false, interval: 30, speed: 18, volume: 100 }; }
}

function callsignJson(cfg) {
    return { text: cfg.text, enabled: cfg.enabled, interval: cfg.interval, speed: cfg.speed, volume: cfg.volume, last: csLastSentAt ? new Date(csLastSentAt).toISOString() : null };
}

function transmitCallsign(reason) {
    if (csBusy) return false;
    const rtNow = readRtState();
    if (rtNow.rx || rtNow.tx) return false;
    const cfg = readCallsign();
    const txt = cfg.text.trim();
    if (!txt) return false;
    try {
        const wav = buildMorseWav(txt, cfg.speed);
        fsSync.mkdirSync(path.dirname(CALLSIGN_WAV), { recursive: true });
        fsSync.writeFileSync(CALLSIGN_WAV, wav);
    } catch(e) { console.error('Morse WAV: ' + e.message); return false; }
    const prevLast = csLastSentAt;
    csBusy = true;
    csLastSentAt = Date.now();
    console.log('Передача позывного в эфир: ' + txt + ' (' + reason + ', ' + cfg.speed + ' WPM, громкость ' + cfg.volume + '%)');
    exec('sudo -n /usr/local/sbin/frn-tx-callsign.sh', (err, stdout, stderr) => {
        csBusy = false;
        if (err) {
            if (err.code === 3) { csLastSentAt = prevLast; csPending = true; console.log('Позывной отложен: линк в эфире'); }
            else console.error('Ошибка передачи позывного: ' + err.message + ' ' + (stderr || '').trim());
        } else console.log('Позывной передан: ' + (stdout || '').trim());
    });
    return true;
}

app.get('/api/callsign', (req, res) => res.json(callsignJson(readCallsign())));

app.post('/api/callsign', (req, res) => {
    const b = req.body || {};
    const cur = readCallsign();
    const out = { text: cur.text, enabled: cur.enabled, interval: cur.interval, speed: cur.speed, volume: cur.volume };
    if (b.text !== undefined) {
        const t = String(b.text).trim();
        if (!t || t.length > 40) return res.status(400).json({ error: 'text: 1..40 символов' });
        out.text = t;
    }
    if (b.enabled !== undefined) out.enabled = !!b.enabled;
    if (b.interval !== undefined) {
        const iv = parseInt(b.interval, 10);
        if ([15, 30, 60].indexOf(iv) < 0) return res.status(400).json({ error: 'interval: 15, 30 или 60' });
        out.interval = iv;
    }
    if (b.speed !== undefined) {
        const sp = parseInt(b.speed, 10);
        if ([12, 18, 24, 30, 36].indexOf(sp) < 0) return res.status(400).json({ error: 'speed: 12, 18, 24, 30 или 36 WPM' });
        out.speed = sp;
    }
    if (b.volume !== undefined) {
        const vl = parseInt(b.volume, 10);
        if (isNaN(vl) || vl < 0 || vl > 100) return res.status(400).json({ error: 'volume: 0..100' });
        out.volume = vl;
    }
    try { fsSync.writeFileSync(CALLSIGN_CONFIG, JSON.stringify(out, null, 2)); }
    catch(e) { return res.status(500).json({ error: e.message }); }
    if (csBusy && out.volume !== undefined) {
        exec('amixer -c 1 sset Speaker ' + out.volume + '%', () => {});
    }
    res.json(callsignJson(out));
});

app.post('/api/callsign/send', (req, res) => {
    if (csBusy) return res.status(409).json({ error: 'передача позывного уже идёт' });
    const rt = readRtState();
    if (rt.rx || rt.tx) {
        csPending = true;
        return res.json({ status: 'queued', message: 'линк сейчас в эфире — позывной будет передан после окончания передачи' });
    }
    if (!transmitCallsign('кнопка «Отправить позывной в эфир»')) return res.status(500).json({ error: 'не удалось подготовить передачу' });
    res.json({ status: 'started' });
});

setInterval(() => {
    try {
        const cfg = readCallsign();
        if (!cfg.enabled || csBusy) return;
        if (Date.now() - csLastSentAt < cfg.interval * 60000) return;
        const rt = readRtState();
        if (rt.rx || rt.tx) return;
        transmitCallsign('по расписанию ' + cfg.interval + ' мин');
    } catch(e) {}
}, 10000);
setInterval(() => {
    try {
        if (!csPending || csBusy) return;
        const rt = readRtState();
        if (rt.rx || rt.tx) return;
        csPending = false;
        transmitCallsign('кнопка «Отправить позывной в эфир» (эфир освободился)');
    } catch(e) {}
}, 2000);

app.get('/api/schedule', (req, res) => res.json(readSchedule()));app.post('/api/schedule', (req, res) => {
    const b = req.body || {};
    const cur = readSchedule();
    const out = { mode1: { enabled: cur.mode1.enabled, time: cur.mode1.time }, mode2: { enabled: cur.mode2.enabled, time: cur.mode2.time } };
    for (const k of ['mode1', 'mode2']) {
        if (!b[k]) continue;
        if (typeof b[k].enabled === 'boolean') out[k].enabled = b[k].enabled;
        if (b[k].time !== undefined) {
            if (typeof b[k].time !== 'string' || !/^([01]\d|2[0-3]):[0-5]\d$/.test(b[k].time)) return res.status(400).json({ error: k + '.time: формат HH:MM' });
            out[k].time = b[k].time;
        }
    }
    try { writeSchedule(out); } catch(e) { return res.status(500).json({ error: e.message }); }
    res.json({ success: true, mode1: out.mode1, mode2: out.mode2 });
});

setInterval(() => {
    if (rebootInProgress) return;
    if (Date.now() - schedStartedAt < 60000) return;
    const now = mskNow();
    const sch = readSchedule();
    for (const k of ['mode1', 'mode2']) {
        if (sch[k].enabled && sch[k].time === now.time) {
            const key = now.date + ' ' + now.time;
            if (schedFired[k] !== key) {
                schedFired[k] = key;
                gracefulReboot('расписание ' + k + ' ' + key + ' МСК');
            }
        }
    }
}, 20000);

app.post('/api/system/reboot', (req, res) => {
    res.json({ status: 'rebooting' });
    gracefulReboot('кнопка веб-панели');
});

app.get('/api/log', async (req, res) => {
    try { res.send(await fs.readFile(FRN_LOG, 'utf8')); }
    catch(e) { res.send('Лог пуст'); }
});

server.listen(PORT, '0.0.0.0', () => {
    console.log('='.repeat(60));
    console.log(`Локально: http://localhost:${PORT}`);
    console.log(`В сети:   http://${getLocalIP()}:${PORT}`);
    console.log('='.repeat(60));
    startGpioMonitor();
    applySavedAudio();
});

const server80 = http.createServer(app);
server80.on('upgrade', (req, socket, head) => {
    wss.handleUpgrade(req, socket, head, (ws) => { wss.emit('connection', ws, req); });
});
server80.on('error', (e) => {
    console.error('Порт 80 недоступен: ' + e.message);
});
server80.listen(80, '::', () => {
    console.log(`Без порта: http://${getLocalIP()}/`);
});

process.on('SIGINT', () => { stopGpioMonitor(); process.exit(); });
process.on('SIGTERM', () => { stopGpioMonitor(); process.exit(); });
