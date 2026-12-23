#!/bin/bash
# ============================================================================
# FRN Web Control 5.8.0 — установочный пакет для FRN-линка
# Платформа: Orange Pi / Raspberry Pi (Armbian / Raspberry Pi OS), пользователь pi
# Автор: RW6HHL (https://github.com/rw6hhl)
#
# ВАЖНО: учётные данные линка (позывной, имя линка, пароль) в пакет НЕ входят —
# их нужно внести самостоятельно после регистрации у администратора FRN
# Dmitry RC3M: https://www.frn.su/
# чат: https://max.ru/join/iwjdWkmSsY3q2nWLnRi8HgDrnCVS-f3Jax572eh3ags
# ============================================================================

VERSION="5.8.0"
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
OK="✅"; ERR="❌"

if [ "$EUID" -eq 0 ]; then
    echo -e "${RED}${ERR} НЕ ЗАПУСКАЙТЕ ОТ ROOT! Используйте пользователя pi${NC}"
    exit 1
fi

echo ""
echo -e "${GREEN}════════════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}   FRN Web Control v${VERSION} — установка${NC}"
echo -e "${GREEN}════════════════════════════════════════════════════════════${NC}"
echo ""
echo -e "${YELLOW}ВАЖНО:${NC} позывной и пароль линка в установочный пакет не входят."
echo "Зарегистрируйте линк у администратора FRN Dmitry RC3M:"
echo "  Сайт: https://www.frn.su/"
echo "  Чат:  https://max.ru/join/iwjdWkmSsY3q2nWLnRi8HgDrnCVS-f3Jax572eh3ags"
echo "После регистрации самостоятельно впишите Callsign, EMailAddress (имя линка) и Password"
echo "в конфиг FRN-клиента (frnconsole.cfg.unix)."
echo ""

# --- FRN-клиент ---
FRN_DIR=""; FRN_BIN_NAME=""
for d in /home/pi/AFRNClient /home/pi/FRNClient /home/pi/frn; do
    if [ -x "$d/AFRNClient" ]; then FRN_DIR="$d"; FRN_BIN_NAME="AFRNClient"; break; fi
    if [ -x "$d/FRNClient" ]; then FRN_DIR="$d"; FRN_BIN_NAME="FRNClient"; break; fi
done
if [ -z "$FRN_DIR" ]; then
    FRN_DIR="/home/pi/AFRNClient"; FRN_BIN_NAME="AFRNClient"
    echo -e "${YELLOW}FRN-клиент не найден — приняты пути по умолчанию: $FRN_DIR${NC}"
else
    echo -e "${CYAN}FRN-клиент: $FRN_DIR ($FRN_BIN_NAME)${NC}"
fi
FRN_BIN="$FRN_DIR/$FRN_BIN_NAME"
FRN_CONFIG="$FRN_DIR/frnconsole.cfg.unix"
if [ ! -f "$FRN_CONFIG" ]; then
    echo -e "${YELLOW}Внимание: конфиг $FRN_CONFIG не найден — не забудьте установить и настроить FRN-клиент.${NC}"
fi

# --- Node.js ---
if ! command -v node >/dev/null 2>&1; then
    echo "Установка Node.js..."
    curl -fsSL https://deb.nodesource.com/setup_18.x | sudo -E bash -
    sudo apt-get install -y nodejs
fi
NODE_BIN=$(command -v node || echo /usr/bin/node)
echo -e "${OK} Node.js: $($NODE_BIN --version 2>/dev/null)"

# --- Каталоги и файлы frn-web ---
mkdir -p /home/pi/frn-web/public /home/pi/frn-web/data /home/pi/frn-web/backup /home/pi/frn-web/logs /home/pi/frn-web/tmp

cat > /home/pi/frn-web/package.json <<'PKG_EOF'
{"name":"frn-web-control","version":"5.8.0","main":"server.js","dependencies":{"express":"^4.22.1","ws":"^8.20.0"}}
PKG_EOF

cat > /home/pi/frn-web/server.js <<'SERVER_JS_EOF'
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
            text: (typeof d.text === 'string' && d.text.trim()) ? d.text.trim().slice(0, 40) : 'N0CALL',
            enabled: !!d.enabled,
            interval: [15, 30, 60].indexOf(iv) >= 0 ? iv : 30,
            speed: [12, 18, 24, 30, 36].indexOf(sp) >= 0 ? sp : 18,
            volume: (vl >= 0 && vl <= 100) ? vl : 100
        };
    } catch(e) { return { text: 'N0CALL', enabled: false, interval: 30, speed: 18, volume: 100 }; }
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
SERVER_JS_EOF

cat > /home/pi/frn-web/public/index.html <<'INDEX_HTML_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>FRN Link Control v5.8.0</title>
    <style>
        :root {
            --bg: #0b1220;
            --card: rgba(255,255,255,0.06);
            --card-border: rgba(255,255,255,0.12);
            --text: #e5e7eb;
            --muted: #94a3b8;
            --accent: #38bdf8;
            --green: #22c55e;
            --red: #ef4444;
            --orange: #f97316;
            --blue: #3b82f6;
            --purple: #a855f7;
        }
        * { margin: 0; padding: 0; box-sizing: border-box; }
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Arial, sans-serif;
            background:
                radial-gradient(1000px 500px at 10% -10%, rgba(56,189,248,0.18) 0%, transparent 60%),
                radial-gradient(900px 500px at 110% 0%, rgba(168,85,247,0.14) 0%, transparent 55%),
                linear-gradient(160deg, #0b1220 0%, #0f172a 50%, #111827 100%);
            min-height: 100vh;
            padding: 16px;
            color: var(--text);
        }
        .container { max-width: 760px; margin: 0 auto; }
        .header {
            background: linear-gradient(135deg, rgba(56,189,248,0.18), rgba(15,23,42,0.9));
            border: 1px solid var(--card-border);
            border-radius: 22px; padding: 22px 18px; margin-bottom: 16px;
            box-shadow: 0 20px 40px rgba(0,0,0,0.45); text-align: center;
        }
        .header h1 { font-size: 1.9rem; letter-spacing: 0.02em; margin-bottom: 6px; }
        .version-badge {
            background: linear-gradient(135deg, #38bdf8, #2563eb); color: #fff;
            padding: 4px 14px; border-radius: 20px; font-size: 0.8rem;
            display: inline-block; margin-bottom: 8px; font-weight: 700;
        }
        .owner-info { font-size: 0.85rem; color: var(--muted); margin-bottom: 10px; }
        .email {
            font-size: 0.9rem; color: #7dd3fc; background: rgba(56,189,248,0.12);
            border: 1px solid rgba(56,189,248,0.25); padding: 6px 15px; border-radius: 20px;
            word-break: break-all; margin: 8px 0; font-weight: 600; display: inline-block;
        }
        .window-id {
            background: rgba(255,255,255,0.06); padding: 3px 12px; border-radius: 15px;
            font-size: 0.7rem; color: var(--muted); display: inline-block; font-family: monospace;
        }
        .hero {
            background: linear-gradient(135deg, rgba(37,99,235,0.55), rgba(15,23,42,0.9));
            border: 1px solid var(--card-border); border-radius: 22px; padding: 16px;
            margin-bottom: 16px; box-shadow: 0 12px 30px rgba(0,0,0,0.35);
        }
        .chip {
            background: rgba(255,255,255,0.14); border: 1px solid rgba(255,255,255,0.2);
            padding: 5px 16px; border-radius: 20px; display: inline-block; margin-bottom: 12px;
            font-weight: 700; font-size: 0.95rem;
        }
        .hero-grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 10px; }
        .hero-item { background: rgba(255,255,255,0.09); padding: 10px; border-radius: 14px; text-align: center; }
        .hero-item .label { font-size: 0.65rem; color: #cbd5e1; text-transform: uppercase; letter-spacing: 0.08em; }
        .hero-item .value { font-size: 0.95rem; font-weight: 700; margin-top: 2px; }
        .mono { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
        .status-bar {
            background: var(--card); border: 1px solid var(--card-border); border-radius: 18px;
            padding: 12px 16px; margin-bottom: 16px; display: flex; justify-content: space-between;
            align-items: center; backdrop-filter: blur(6px);
        }
        .status-left { display: flex; align-items: center; gap: 10px; }
        .status-led { width: 12px; height: 12px; border-radius: 50%; background: var(--red); box-shadow: 0 0 8px rgba(239,68,68,0.6); }
        .status-led.active { background: var(--green); box-shadow: 0 0 12px var(--green); }
        .status-text { font-weight: 700; font-size: 0.95rem; }
        .current-network {
            background: rgba(56,189,248,0.15); border: 1px solid rgba(56,189,248,0.35);
            padding: 4px 14px; border-radius: 20px; font-size: 0.8rem; font-weight: 700; color: #e0f2fe;
        }
        .section {
            background: var(--card); border: 1px solid var(--card-border); border-radius: 22px;
            padding: 18px; margin-bottom: 16px; backdrop-filter: blur(6px);
            box-shadow: 0 10px 30px rgba(0,0,0,0.25);
        }
        .section-title {
            font-size: 0.95rem; margin-bottom: 14px; display: flex; align-items: center; gap: 8px;
            font-weight: 700; border-bottom: 1px solid rgba(255,255,255,0.1); padding-bottom: 10px;
            letter-spacing: 0.03em; cursor: pointer; user-select: none;
        }
        .section-title:hover { opacity: 0.85; }
        .collapse-icon { font-size: 0.9rem; transition: transform 0.3s; }
        .collapse-icon.collapsed { transform: rotate(-90deg); }
        .section-content { transition: all 0.3s ease; overflow: hidden; }
        .section-content.collapsed { display: none; }
        /* Звук */
        .audio-row { margin-bottom: 18px; }
        .audio-row:last-child { margin-bottom: 0; }
        .audio-head { display: flex; align-items: baseline; gap: 8px; flex-wrap: wrap; margin-bottom: 8px; }
        .audio-name { font-size: 1rem; font-weight: 700; color: #f8fafc; }
        .audio-sub { font-size: 0.72rem; color: var(--muted); flex: 1; min-width: 140px; }
        .audio-val { font-size: 1rem; font-weight: 700; color: var(--accent); font-family: ui-monospace, Consolas, monospace; }
        input[type=range] {
            -webkit-appearance: none; appearance: none; width: 100%; height: 10px; border-radius: 6px;
            background: linear-gradient(90deg, #38bdf8, #6366f1); outline: none; cursor: pointer;
        }
        input[type=range]::-webkit-slider-thumb {
            -webkit-appearance: none; appearance: none; width: 26px; height: 26px; border-radius: 50%;
            background: #f8fafc; border: 3px solid #38bdf8; box-shadow: 0 2px 8px rgba(0,0,0,0.5); cursor: pointer;
        }
        input[type=range]::-moz-range-thumb {
            width: 22px; height: 22px; border-radius: 50%; background: #f8fafc; border: 3px solid #38bdf8; cursor: pointer;
        }
        .scale-labels { display: flex; justify-content: space-between; margin-top: 4px; font-size: 0.68rem; color: var(--muted); }
        /* GPIO */
        .gpio-indicator { background: rgba(56,189,248,0.08); border: 1px solid rgba(56,189,248,0.25); border-radius: 14px; padding: 12px; margin-bottom: 14px; }
        .gpio-led { width: 16px; height: 16px; border-radius: 50%; display: inline-block; margin-right: 8px; vertical-align: middle; }
        .gpio-led.input-waiting, .gpio-led.output-waiting { background: #64748b; }
        .gpio-led.input-active { background: var(--green); box-shadow: 0 0 10px var(--green); animation: pulse-green 1s infinite; }
        .gpio-led.output-active { background: var(--red); box-shadow: 0 0 10px var(--red); animation: pulse-red 1s infinite; }
        .gpio-led.processing { background: var(--orange); box-shadow: 0 0 10px var(--orange); animation: pulse-orange 0.5s infinite; }
        @keyframes pulse-green { 0% { opacity: 1; } 50% { opacity: 0.55; } 100% { opacity: 1; } }
        @keyframes pulse-red { 0% { opacity: 1; } 50% { opacity: 0.55; } 100% { opacity: 1; } }
        @keyframes pulse-orange { 0% { opacity: 1; } 50% { opacity: 0.5; } 100% { opacity: 1; } }
        .gpio-row { display: flex; justify-content: space-between; align-items: center; margin-bottom: 8px; font-size: 0.9rem; }
        .gpio-duration { background: rgba(255,255,255,0.05); border: 1px solid var(--card-border); padding: 12px; border-radius: 14px; margin-top: 10px; }
        .gpio-duration label { display: block; color: #cbd5e1; font-size: 0.72rem; font-weight: 700; margin-bottom: 8px; text-transform: uppercase; letter-spacing: 0.04em; }
        .duration-value { font-weight: 700; color: var(--accent); }
        .duration-units { font-size: 0.7rem; color: var(--muted); margin-left: 4px; }
        .gpio-pins { background: rgba(245,158,11,0.12); border: 1px solid rgba(245,158,11,0.3); border-radius: 10px; padding: 10px; margin-top: 12px; font-size: 0.72rem; color: #fde68a; text-align: center; line-height: 1.5; }
        /* Формы */
        .row { margin-bottom: 12px; }
        .row label { display: block; color: #cbd5e1; font-size: 0.72rem; font-weight: 700; margin-bottom: 5px; text-transform: uppercase; letter-spacing: 0.04em; }
        .row select {
            width: 100%; padding: 10px 12px; border: 1px solid var(--card-border); border-radius: 12px;
            background: rgba(15,23,42,0.85); color: var(--text); cursor: pointer; font-size: 0.9rem;
        }
        .btn-group { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 14px; }
        .btn {
            flex: 1; min-width: 96px; padding: 11px 10px; border: none; border-radius: 14px;
            font-size: 0.8rem; font-weight: 700; cursor: pointer; color: white;
            display: flex; align-items: center; justify-content: center; gap: 5px;
            transition: transform 0.15s, filter 0.15s; letter-spacing: 0.02em;
        }
        .btn:active { transform: scale(0.96); }
        .btn:disabled { opacity: 0.5; cursor: not-allowed; }
        .btn-red { background: linear-gradient(135deg, #ef4444, #b91c1c); }
        .btn-blue { background: linear-gradient(135deg, #3b82f6, #1d4ed8); }
        .btn-green { background: linear-gradient(135deg, #22c55e, #15803d); }
        .btn-orange { background: linear-gradient(135deg, #f97316, #c2410c); }
        .btn-purple { background: linear-gradient(135deg, #a855f7, #7e22ce); }
        .btn-gray { background: linear-gradient(135deg, #64748b, #334155); }
        .btn-block { width: 100%; flex: none; }
        .hint { margin-top: 8px; font-size: 0.72rem; color: var(--muted); line-height: 1.4; }
        .footer { text-align: center; color: var(--muted); font-size: 0.75rem; margin-top: 16px; padding: 12px; background: rgba(0,0,0,0.3); border-radius: 16px; border: 1px solid var(--card-border); }
        .toast {
            position: fixed; bottom: 20px; right: 20px; background: #0f172a; color: var(--text);
            border: 1px solid var(--card-border); border-left: 4px solid var(--green);
            padding: 10px 20px; border-radius: 12px; display: none; align-items: center; gap: 8px;
            z-index: 1000; box-shadow: 0 8px 24px rgba(0,0,0,0.5);
        }
        .toast.error { border-left-color: var(--red); }
        .toast.show { display: flex; }
        /* Модальное окно и оверлей перезагрузки */
        .modal-backdrop {
            position: fixed; inset: 0; background: rgba(2,6,23,0.75); display: none;
            align-items: center; justify-content: center; z-index: 1100; padding: 16px;
        }
        .modal-backdrop.show { display: flex; }
        .modal {
            background: #0f172a; border: 1px solid var(--card-border); border-radius: 20px;
            padding: 22px; max-width: 420px; width: 100%; box-shadow: 0 20px 50px rgba(0,0,0,0.6);
        }
        .modal h2 { font-size: 1.15rem; margin-bottom: 10px; }
        .modal p { font-size: 0.88rem; color: #cbd5e1; line-height: 1.5; margin-bottom: 16px; }
        .modal code { background: rgba(255,255,255,0.1); padding: 1px 5px; border-radius: 5px; font-size: 0.85em; }
        .modal-actions { display: flex; gap: 10px; }
        .reboot-overlay {
            position: fixed; inset: 0; background: rgba(2,6,23,0.92); display: none; flex-direction: column;
            align-items: center; justify-content: center; gap: 16px; z-index: 1200; text-align: center;
            font-size: 1.05rem; font-weight: 600;
        }
        .reboot-overlay.show { display: flex; }
        .reboot-overlay small { font-weight: 400; color: var(--muted); }
        .spinner {
            width: 44px; height: 44px; border-radius: 50%; border: 4px solid rgba(255,255,255,0.15);
            border-top-color: var(--accent); animation: spin 0.9s linear infinite;
        }
        @keyframes spin { to { transform: rotate(360deg); } }
        @media (max-width: 600px) {
            .btn-group { flex-direction: column; }
            .btn { width: 100%; }
            .hero-grid { grid-template-columns: repeat(2, 1fr); }
            .header h1 { font-size: 1.55rem; }
        }
        /* Расписание перезагрузки */
        .schedule-row { display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap; background: rgba(255,255,255,0.05); border: 1px solid var(--card-border); border-radius: 14px; padding: 10px 12px; margin-bottom: 10px; }
        .schedule-row label { display: flex; align-items: center; gap: 8px; font-size: 0.9rem; font-weight: 600; cursor: pointer; }
        .schedule-row input[type=checkbox] { width: 20px; height: 20px; accent-color: #38bdf8; cursor: pointer; }
        .schedule-row input[type=time] { background: rgba(15,23,42,0.85); color: var(--text); border: 1px solid var(--card-border); border-radius: 10px; padding: 7px 10px; font-size: 0.95rem; font-family: ui-monospace, Consolas, monospace; }
        /* Сворачиваемые разделы под кнопками */
        .section-toggle { width: 100%; background: none; border: none; color: var(--text); font: inherit; font-size: 0.95rem; font-weight: 700; letter-spacing: 0.03em; cursor: pointer; display: flex; align-items: center; justify-content: space-between; gap: 8px; padding: 0 0 10px 0; border-bottom: 1px solid rgba(255,255,255,0.1); text-align: left; }
        .section-toggle .t-left { display: flex; align-items: center; gap: 8px; }
        .section-toggle .arrow { color: var(--accent); font-size: 0.9rem; transition: transform 0.2s; }
        .section-toggle.open .arrow { transform: rotate(90deg); }
        .section-toggle + .section-body { display: none; padding-top: 14px; }
        .section-toggle.open + .section-body { display: block; }        /* Индикаторы Приём / Передача: подсветка строки */
        .rt-panel { display: grid; grid-template-columns: 1fr; gap: 10px; margin-bottom: 16px; }
        .rt-item { display: flex; align-items: center; gap: 10px; background: var(--card); border: 1px solid var(--card-border); border-radius: 18px; padding: 12px 16px; backdrop-filter: blur(6px); font-weight: 700; letter-spacing: 0.04em; font-size: 0.95rem; transition: background 0.2s, border-color 0.2s, box-shadow 0.2s; }
        .rt-dot { width: 16px; height: 16px; border-radius: 50%; background: #475569; flex: 0 0 auto; }
        .rt-state { margin-left: auto; font-size: 0.72rem; font-weight: 500; color: var(--muted); }
        .rt-item.rx-on { background: rgba(34,197,94,0.3); border-color: var(--green); box-shadow: 0 0 22px rgba(34,197,94,0.55), inset 0 0 18px rgba(34,197,94,0.35); }
        .rt-item.rx-on .rt-dot { background: var(--green); box-shadow: 0 0 12px var(--green); }
        .rt-item.rx-on .rt-state { color: #bbf7d0; }
        .rt-item.tx-on { background: rgba(239,68,68,0.3); border-color: var(--red); box-shadow: 0 0 22px rgba(239,68,68,0.55), inset 0 0 18px rgba(239,68,68,0.35); }
        .rt-item.tx-on .rt-dot { background: var(--red); box-shadow: 0 0 12px var(--red); animation: pulse-red 0.8s infinite; }
        .rt-item.tx-on .rt-state { color: #fecaca; }
        /* Передача позывного */
        .cs-row { margin-bottom: 12px; }
        .cs-row label { display: block; color: #cbd5e1; font-size: 0.72rem; font-weight: 700; margin-bottom: 5px; text-transform: uppercase; letter-spacing: 0.04em; }
        .cs-input { width: 100%; padding: 10px 12px; border: 1px solid var(--card-border); border-radius: 12px; background: rgba(15,23,42,0.85); color: var(--text); font-size: 1.05rem; font-family: ui-monospace, Consolas, monospace; letter-spacing: 0.1em; }
        .cs-int { display: flex; gap: 8px; }
        .cs-int-btn { flex: 1; padding: 10px 8px; border-radius: 12px; border: 1px solid var(--card-border); background: rgba(15,23,42,0.85); color: var(--text); font-weight: 700; cursor: pointer; }
        .cs-int-btn.active { border-color: var(--accent); background: rgba(56,189,248,0.25); color: #e0f2fe; }
        /* Ограничение передачи */
        .limit-btns { display: flex; flex-wrap: wrap; gap: 8px; }
        .limit-btn { flex: 1; min-width: 78px; padding: 12px 8px; border-radius: 14px; border: 1px solid var(--card-border); background: rgba(15,23,42,0.85); color: var(--text); font-weight: 700; font-size: 0.9rem; cursor: pointer; }
        .limit-btn.active { border-color: var(--accent); background: rgba(56,189,248,0.25); color: #e0f2fe; box-shadow: 0 0 12px rgba(56,189,248,0.35); }        /* Компактная шапка (v5.8.0) */
        .topbar { background: linear-gradient(120deg, rgba(56,189,248,0.14), rgba(15,23,42,0.92)); border: 1px solid var(--card-border); border-radius: 16px; padding: 10px 12px; margin-bottom: 12px; display: flex; flex-direction: column; gap: 7px; }
        .topbar-row { display: flex; align-items: center; gap: 7px; flex-wrap: wrap; }
        .topbar .brand { font-weight: 800; font-size: 0.98rem; color: #f8fafc; letter-spacing: 0.02em; }
        .topbar .ver { font-size: 0.64rem; font-weight: 700; color: #fff; background: linear-gradient(135deg, #38bdf8, #2563eb); padding: 2px 8px; border-radius: 10px; }
        .topbar .chip { background: rgba(255,255,255,0.14); border: 1px solid rgba(255,255,255,0.2); padding: 2px 10px; border-radius: 12px; font-weight: 700; font-size: 0.8rem; margin: 0; display: inline-block; }
        .topbar .email { font-size: 0.76rem; color: #7dd3fc; background: rgba(56,189,248,0.12); border: 1px solid rgba(56,189,248,0.25); padding: 2px 10px; border-radius: 12px; margin: 0; word-break: break-all; }
        .topbar .owner { font-size: 0.66rem; color: var(--muted); }
        .topbar .window-id { font-size: 0.6rem; color: var(--muted); font-family: monospace; margin-left: auto; padding: 0; background: none; }
        .topbar-grid { display: grid; grid-template-columns: 1.5fr 1.4fr 0.7fr 0.9fr; gap: 6px; }
        .topbar .cel { display: flex; flex-direction: column; background: rgba(255,255,255,0.06); border-radius: 9px; padding: 4px 9px; min-width: 0; }
        .topbar .cel i { font-style: normal; font-size: 0.55rem; color: #94a3b8; text-transform: uppercase; letter-spacing: 0.05em; }
        .topbar .cel b { font-size: 0.78rem; font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        @media (max-width: 600px) { .topbar-grid { grid-template-columns: repeat(2, 1fr); } }    </style></head>
<body>
    <div class="container">
        <div class="topbar">
            <div class="topbar-row">
                <span class="brand">FRN Link</span>
                <span class="ver">v5.8.0</span>
                <span class="chip" id="linkCallsign">Загрузка...</span>
                <span class="email" id="linkEmail">Загрузка...</span>
                <span class="owner">RW6HHL</span>
                <span class="window-id" id="windowInfo">Загрузка...</span>
            </div>
            <div class="topbar-grid">
                <span class="cel"><i>ЧАСТОТА</i><b class="mono" id="linkFrequency">---</b></span>
                <span class="cel"><i>ГОРОД</i><b id="linkCity">---</b></span>
                <span class="cel"><i>ПОРТ</i><b class="mono" id="linkPort">---</b></span>
                <span class="cel"><i>КОМНАТА</i><b id="linkRoom">---</b></span>
            </div>
        </div>

        <div class="status-bar">
            <div class="status-left"><span class="status-led" id="statusLed"></span><span class="status-text" id="statusText">Проверка...</span></div>
            <div class="current-network" id="currentNetwork">-</div>
        </div>

        <div class="rt-panel">
            <div class="rt-item" id="rxBox"><span class="rt-dot" id="rxDot"></span><span>ПЕРЕДАЧА В ЭФИР</span><span class="rt-state" id="rxState">нет</span></div>
            <div class="rt-item" id="txBox"><span class="rt-dot" id="txDot"></span><span>ПРИЁМ - ПЕРЕДАЧА В ЛИНК</span><span class="rt-state" id="txState">нет</span></div>
        </div>

        <div class="section">
            <button class="section-toggle" onclick="toggleSection(this)" type="button"><span class="t-left"><span>🔊</span> ЗВУК</span><span class="arrow">▶</span></button>
            <div class="section-body">
                <div class="audio-row">
                    <div class="audio-head">
                        <span class="audio-name">Звук в эфир</span>
                        <span class="audio-sub">громкость того, что с сервера идёт в радиостанцию</span>
                        <span class="audio-val" id="spkValue">--%</span>
                    </div>
                    <input type="range" id="spkVolume" min="0" max="100" step="1" value="57">
                    <div class="scale-labels"><span>тихо</span><span>максимум</span></div>
                </div>
                <div class="audio-row">
                    <div class="audio-head">
                        <span class="audio-name">Звук в Сеть</span>
                        <span class="audio-sub">уровень микрофона (с радиостанции в эфир FRN)</span>
                        <span class="audio-val" id="micValue">--%</span>
                    </div>
                    <input type="range" id="micVolume" min="0" max="100" step="1" value="79">
                    <div class="scale-labels"><span>тихо</span><span>максимум</span></div>
                </div>
                <button class="btn btn-purple btn-block" onclick="saveAudioSettings()" id="saveAudioBtn" style="margin-top:12px">💾 ЗАПОМНИТЬ НАСТРОЙКИ ЗВУКА</button>
                <div class="hint">Сохраняет текущие уровни «Звук в эфир» и «Звук в Сеть» — они будут восстановлены после перезагрузки Линка.</div>
            </div>
        </div>

        <div class="section">
            <button class="section-toggle" onclick="toggleSection(this)" type="button"><span class="t-left"><span>🛡️</span> МОДУЛЬНАЯ ЗАЩИТА ОТ ПОМЕХ COS</span><span class="arrow">▶</span></button>
            <div class="section-body" id="gpioSectionContent">
                <div class="gpio-indicator">
                    <div class="gpio-row">
                        <span><span class="gpio-led input-waiting" id="inputLed"></span>ВХОД GPIO13 (радиостанция)</span>
                        <span id="inputStatusText">ожидание</span>
                    </div>
                    <div class="gpio-row">
                        <span><span class="gpio-led output-waiting" id="outputLed"></span>ВЫХОД GPIO14 (после обработки)</span>
                        <span id="outputStatusText">ожидание</span>
                    </div>
                    <div class="gpio-row" style="font-size: 0.72rem; color: var(--muted);">
                        <span>Длительность сигнала:</span>
                        <span id="gpioDuration">0.0 сек / 0 ед.</span>
                    </div>
                </div>
                <div class="gpio-duration">
                    <label>МИНИМАЛЬНАЯ ДЛИТЕЛЬНОСТЬ СИГНАЛА <span class="duration-value" id="durationValue">0.5</span> сек <span class="duration-units" id="durationUnits">(900 ед.)</span></label>
                    <input type="range" id="rxDuration" min="0" max="2.0" step="0.1" value="0.5">
                    <div class="scale-labels">
                        <span>0.0 сек (0 ед.)</span>
                        <span>1.0 сек (1800 ед.)</span>
                        <span>2.0 сек (3600 ед.)</span>
                    </div>
                </div>
                <button class="btn btn-purple btn-block" onclick="saveGpioConfig()" style="margin-top:10px">СОХРАНИТЬ НАСТРОЙКИ</button>
                <div class="gpio-pins">
                    МОДУЛЬНАЯ АРХИТЕКТУРА (v5.8.0):<br>
                    ВХОД COS: GPIO13 — ЗЕЛЁНЫЙ при сигнале<br>
                    УЗЕЛ ОБРАБОТКИ: задержка + фильтрация помех<br>
                    ВЫХОД: GPIO14 — КРАСНЫЙ после обработки<br>
                    Перемычка: GPIO14 → GPIO2 (COS сигнал на FRN)<br>
                    Автоматический экспорт GPIO при загрузке
                </div>
            </div>
        </div>

        <div class="section">
            <button class="section-toggle" onclick="toggleSection(this)" type="button"><span class="t-left"><span>⚙️</span> НАСТРОЙКИ ЛИНКА</span><span class="arrow">▶</span></button>
            <div class="section-body">
            <div class="row"><label>СЕРВЕР FRN</label><select id="server" onchange="updateRooms()"><option value="frn.hamcom.ru:9010">frn.hamcom.ru:9010</option><option value="kavkaz.qrz.ru:10024">kavkaz.qrz.ru:10024</option></select></div>
            <div class="row"><label>КОМНАТА</label><select id="network"></select></div>
            <div class="btn-group">
                <button class="btn btn-red" onclick="disconnectFRN()" id="disconnectBtn">РАЗЪЕДИНИТЬ</button>
                <button class="btn btn-blue" onclick="saveConfig()" id="saveBtn1">СОХРАНИТЬ</button>
                <button class="btn btn-green" onclick="connectFRN()" id="connectBtn">СОЕДИНИТЬ</button>
                <button class="btn btn-orange" onclick="restartFRN()" id="restartBtn">ПЕРЕЗАПУСК FRN</button>
            </div>
            </div>
        </div>

        <div class="section">
            <button class="section-toggle" onclick="toggleSection(this)" type="button"><span class="t-left"><span>⚡</span> СИСТЕМА</span><span class="arrow">▶</span></button>
            <div class="section-body">
            <button class="btn btn-red btn-block" onclick="openRebootModal()" id="rebootBtn">🔄 ПЕРЕГРУЗИТЬ ЛИНК (sudo reboot)</button>
            <div class="hint">Перезагрузка всего узла Orange Pi. Соединение с FRN-сервером прервётся примерно на 1–2 минуты; страница сама дождётся возврата узла.</div>
            </div>
        </div>

        <div class="section">
            <button class="section-toggle" onclick="toggleSection(this)" type="button"><span class="t-left"><span>⏱️</span> ОГРАНИЧЕНИЕ ПЕРЕДАЧИ</span><span class="arrow">▶</span></button>
            <div class="section-body">
            <div class="limit-btns" id="limitBtns">
                <button class="limit-btn" data-sec="60" onclick="setTxLimit(60)">60 сек</button>
                <button class="limit-btn" data-sec="120" onclick="setTxLimit(120)">120 сек</button>
                <button class="limit-btn" data-sec="180" onclick="setTxLimit(180)">180 сек</button>
                <button class="limit-btn" data-sec="240" onclick="setTxLimit(240)">240 сек</button>
                <button class="limit-btn" data-sec="360" onclick="setTxLimit(360)">360 сек</button>
            </div>
            <div class="hint" id="limitStatus">Максимальная длительность непрерывной передачи в эфир. При превышении передача прерывается.</div>
            </div>
        </div>
        <div class="section">
            <button class="section-toggle" onclick="toggleSection(this)" type="button"><span class="t-left"><span>📡</span> ПЕРЕДАЧА ПОЗЫВНОГО ЛИНКА</span><span class="arrow">▶</span></button>
            <div class="section-body">
            <div class="cs-row">
                <label>ТЕКСТ ПОЗЫВНОГО (азбука Морзе)</label>
                <input type="text" class="cs-input" id="csText" maxlength="40" placeholder="N0CALL" value="N0CALL">
            </div>
            <div class="cs-row">
                <label>ПЕРЕДАВАТЬ ПОЗЫВНОЙ КАЖДЫЕ</label>
                <div class="cs-int" id="csInterval">
                    <button class="cs-int-btn" data-min="15" onclick="setCsInterval(15)">15 мин</button>
                    <button class="cs-int-btn" data-min="30" onclick="setCsInterval(30)">30 мин</button>
                    <button class="cs-int-btn" data-min="60" onclick="setCsInterval(60)">60 мин</button>
                </div>
            </div>
            <div class="cs-row">
                <label>СКОРОСТЬ ПЕРЕДАЧИ (WPM, слов/мин)</label>
                <div class="cs-int" id="csSpeed">
                    <button class="cs-int-btn" data-speed="12" onclick="setCsSpeed(12)">12</button>
                    <button class="cs-int-btn" data-speed="18" onclick="setCsSpeed(18)">18</button>
                    <button class="cs-int-btn" data-speed="24" onclick="setCsSpeed(24)">24</button>
                    <button class="cs-int-btn" data-speed="30" onclick="setCsSpeed(30)">30</button>
                    <button class="cs-int-btn" data-speed="36" onclick="setCsSpeed(36)">36</button>
                </div>
                <div class="hint">Пока идёт передача в эфир (активна строка «ПЕРЕДАЧА В ЭФИР»), позывной не передаётся — отправка ждёт освобождения эфира.</div>
            </div>
            <div class="cs-row">
                <label>ГРОМКОСТЬ ПЕРЕДАЧИ ПОЗЫВНОГО <span class="audio-val" id="csVolValue">100%</span></label>
                <input type="range" id="csVolume" min="0" max="100" step="1" value="100">
                <div class="scale-labels"><span>тихо</span><span>максимум</span></div>
                <div class="hint">Громкость 100% — регулируется онлайн, в том числе прямо во время передачи позывного.</div>
            </div>
            <div class="btn-group">
                <button class="btn btn-green" onclick="toggleCsMode()" id="csToggleBtn">ВКЛЮЧИТЬ РЕЖИМ</button>
                <button class="btn btn-orange" onclick="sendCsNow()" id="csSendBtn">ОТПРАВИТЬ ПОЗЫВНОЙ В ЭФИР</button>
            </div>
            <div class="hint" id="csStatus">Режим выключен. Пауза перед передачей и после — 3 сек.</div>
            </div>
        </div>
        <div class="section">
            <button class="section-toggle" onclick="toggleSection(this)" type="button"><span class="t-left"><span>⏰</span> ПЕРЕЗАГРУЗКА ЛИНКА ПО ВРЕМЕНИ (МСК)</span><span class="arrow">▶</span></button>
            <div class="section-body">
            <div class="schedule-row">
                <label><input type="checkbox" id="sched1Enabled"> Режим 1 — ежедневно в</label>
                <input type="time" id="sched1Time" value="03:00">
            </div>
            <div class="schedule-row">
                <label><input type="checkbox" id="sched2Enabled"> Режим 2 — ежедневно в</label>
                <input type="time" id="sched2Time" value="15:00">
            </div>
            <button class="btn btn-purple btn-block" onclick="saveSchedule()" style="margin-top:10px">СОХРАНИТЬ РАСПИСАНИЕ</button>
            <div class="hint" id="schedStatus">Время указано по Москве (MSK). При срабатывании сервис FRN плавно останавливается, затем узел перезагружается.</div>
            </div>
        </div>
        <div class="footer">
            <div>FRN Web Control v5.8.0 | RW6HHL 2026 | Вход: Зелёный · Выход: Красный</div>
            <div style="margin-top:4px; font-size:0.7rem;">Линк: <span id="footerEmail"></span></div>
        </div>
    </div>

    <div class="modal-backdrop" id="rebootModal" onclick="if(event.target===this)closeRebootModal()">
        <div class="modal">
            <h2>Перезагрузить Линк?</h2>
            <p>Узел Orange Pi будет перезагружен командой <code>sudo reboot</code>. Соединение с FRN-сервером прервётся примерно на 1–2 минуты.</p>
            <div class="modal-actions">
                <button class="btn btn-gray" onclick="closeRebootModal()">ОТМЕНА</button>
                <button class="btn btn-red" onclick="confirmReboot()" id="rebootConfirmBtn">ПЕРЕЗАГРУЗИТЬ</button>
            </div>
        </div>
    </div>

    <div class="reboot-overlay" id="rebootOverlay">
        <div class="spinner"></div>
        <div>Перезагрузка узла…<br><small>ожидание возврата связи</small></div>
    </div>

    <div id="toast" class="toast"><span id="toastIcon">✅</span><span id="toastMessage">Сообщение</span></div>

    <script>
        var windowId = "win_" + Math.random().toString(36).substr(2, 9);
        document.getElementById("windowInfo").innerHTML = "ID " + windowId.substr(0,8);
        var ROOMS = { "frn.hamcom.ru:9010": ["Test", "Regions", "Rus26", "Rus05", "Rus50", "Rus64", "Rus76", "Rus95"], "kavkaz.qrz.ru:10024": ["Test", "Kavkaz", "FRN", "SVXREFLECTOR", "NET1", "NET2", "NET3"] };
        var isActionInProgress = false, ws = null, gpioSectionCollapsed = false;
        var audioTimers = { speaker: null, mic: null };

        function secToUnits(sec) { return Math.round(sec * 1800); }

        function toggleSection(btn) {
            var body = btn.nextElementSibling;
            if (!body) return;
            var open = body.classList.toggle("open");
            btn.classList.toggle("open", open);
            var arrow = btn.querySelector(".arrow");
            if (arrow) arrow.textContent = open ? "▼" : "▶";
        }

        function showToast(m, e) {
            var t = document.getElementById("toast");
            var icon = document.getElementById("toastIcon");
            var msg = document.getElementById("toastMessage");
            if (e === undefined) e = false;
            icon.textContent = e ? "❌" : "✅";
            msg.textContent = m;
            t.classList.toggle("error", e);
            t.classList.add("show");
            setTimeout(function() { t.classList.remove("show"); }, 2000);
        }

        function setButtonsLoading(l) {
            isActionInProgress = l;
            var btns = ["disconnectBtn", "saveBtn1", "connectBtn", "restartBtn"];
            for (var i = 0; i < btns.length; i++) {
                var b = document.getElementById(btns[i]);
                if (b) b.disabled = l;
            }
        }

        function updateRooms() {
            var s = document.getElementById("server").value;
            var n = document.getElementById("network");
            var cur = n.value;
            var rooms = ROOMS[s] || [];
            var html = "";
            for (var i = 0; i < rooms.length; i++) {
                var selected = (rooms[i] === cur) ? "selected" : "";
                html += "<option value=\"" + rooms[i] + "\" " + selected + ">" + rooms[i] + "</option>";
            }
            n.innerHTML = html;
        }

        function initWebSocket() {
            var p = location.protocol === "https:" ? "wss:" : "ws:";
            ws = new WebSocket(p + "//" + location.host + "/ws");
            ws.onmessage = function(e) {
                try {
                    var d = JSON.parse(e.data);
                    if (d.type === "gpio") updateGpioIndicator(d.state);
                } catch (e) {}
            };
            ws.onclose = function() { setTimeout(initWebSocket, 3000); };
        }

        function updateGpioIndicator(s) {
            var inputLed = document.getElementById("inputLed");
            var outputLed = document.getElementById("outputLed");
            var inputStatus = document.getElementById("inputStatusText");
            var outputStatus = document.getElementById("outputStatusText");
            var durationSpan = document.getElementById("gpioDuration");

            if (s.processing) {
                inputLed.className = "gpio-led input-active";
                inputStatus.innerHTML = "СИГНАЛ ПРИНЯТ!";
                outputLed.className = "gpio-led processing";
                outputStatus.innerHTML = "ОБРАБОТКА... Ждём " + document.getElementById("durationValue").innerText + " сек";
                var units = secToUnits(parseFloat(document.getElementById("rxDuration").value));
                durationSpan.innerHTML = "ожидание " + units + " ед.";
            } else if (s.active) {
                inputLed.className = "gpio-led input-active";
                inputStatus.innerHTML = "СИГНАЛ ПРИНЯТ!";
                outputLed.className = "gpio-led output-active";
                outputStatus.innerHTML = "ВЫХОД АКТИВЕН";
                var units2 = secToUnits(s.duration);
                durationSpan.innerHTML = s.duration.toFixed(1) + " сек / " + units2 + " ед.";
            } else {
                inputLed.className = "gpio-led input-waiting";
                inputStatus.innerHTML = "Ожидание сигнала";
                outputLed.className = "gpio-led output-waiting";
                outputStatus.innerHTML = "Ожидание";
                durationSpan.innerHTML = "0.0 сек / 0 ед.";
            }
        }

        async function loadGpioConfig() {
            var r = await fetch("/api/gpio/config");
            var c = await r.json();
            var s = document.getElementById("rxDuration");
            var v = document.getElementById("durationValue");
            var u = document.getElementById("durationUnits");
            s.value = c.rx_gpio2_duration;
            var val = c.rx_gpio2_duration;
            v.innerHTML = val.toFixed(1);
            u.innerHTML = "(" + secToUnits(val) + " ед.)";
            s.oninput = function() {
                v.innerHTML = this.value;
                u.innerHTML = "(" + secToUnits(parseFloat(this.value)) + " ед.)";
            };
        }

        async function saveGpioConfig() {
            var d = parseFloat(document.getElementById("rxDuration").value);
            var r = await fetch("/api/gpio/config", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ rx_gpio2_duration: d }) });
            var data = await r.json();
            if (data.success) showToast("Защита: " + d.toFixed(1) + " сек (" + secToUnits(d) + " ед.)");
            else showToast("Ошибка сохранения", true);
        }

        /* ----- Звук: «Звук в эфир» (Speaker) и «Звук в Сеть» (Mic Capture) ----- */
        function setAudioUi(kind, val) {
            var slider = document.getElementById(kind === "speaker" ? "spkVolume" : "micVolume");
            var label = document.getElementById(kind === "speaker" ? "spkValue" : "micValue");
            if (val === null || val === undefined) return;
            slider.value = val;
            label.textContent = val + "%";
        }

        async function loadAudio() {
            try {
                var r = await fetch("/api/audio");
                var d = await r.json();
                if (d.error) { showToast("Звук: " + d.error, true); return; }
                setAudioUi("speaker", d.speaker);
                setAudioUi("mic", d.mic);
            } catch (e) { showToast("Не удалось прочитать уровни звука", true); }
        }

        function onAudioInput(kind) {
            var slider = document.getElementById(kind === "speaker" ? "spkVolume" : "micVolume");
            var label = document.getElementById(kind === "speaker" ? "spkValue" : "micValue");
            label.textContent = slider.value + "%";
            clearTimeout(audioTimers[kind]);
            audioTimers[kind] = setTimeout(function() { applyAudioLevel(kind, parseInt(slider.value, 10)); }, 300);
        }

        async function applyAudioLevel(kind, val) {
            try {
                var body = {};
                body[kind] = val;
                var r = await fetch("/api/audio", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
                var d = await r.json();
                if (!r.ok || d.error) { showToast("Ошибка звука: " + (d.error || r.status), true); return; }
                setAudioUi("speaker", d.speaker);
                setAudioUi("mic", d.mic);
                showToast((kind === "speaker" ? "Звук в эфир: " : "Звук в Сеть: ") + val + "%");
            } catch (e) { showToast("Ошибка применения звука", true); }
        }

        /* ----- Перезагрузка узла (sudo reboot) ----- */
        var rebootPollTimer = null;
        function openRebootModal() { document.getElementById("rebootModal").classList.add("show"); }
        function closeRebootModal() { document.getElementById("rebootModal").classList.remove("show"); }

        async function confirmReboot() {
            closeRebootModal();
            document.getElementById("rebootOverlay").classList.add("show");
            try { await fetch("/api/system/reboot", { method: "POST" }); } catch (e) {}
            rebootPollTimer = setTimeout(waitForReboot, 6000);
        }

        function waitForReboot() {
            fetch("/api/status", { cache: "no-store" })
                .then(function(r) { return r.json(); })
                .then(function(d) {
                    if (d && d.status === "ok") { location.reload(); return; }
                    rebootPollTimer = setTimeout(waitForReboot, 3000);
                })
                .catch(function() { rebootPollTimer = setTimeout(waitForReboot, 3000); });
        }

        async function saveAudioSettings() {
            try {
                var r = await fetch("/api/audio/save", { method: "POST" });
                var d = await r.json();
                if (!r.ok || d.error) { showToast("Ошибка сохранения звука: " + (d.error || r.status), true); return; }
                setAudioUi("speaker", d.speaker);
                setAudioUi("mic", d.mic);
                showToast("Звук запомнен: в эфир " + d.speaker + "%, в сеть " + d.mic + "%");
            } catch(e) { showToast("Ошибка сохранения звука", true); }
        }

        async function updateRt() {
            try {
                var r = await fetch("/api/rt");
                var d = await r.json();
                var rx = document.getElementById("rxBox");
                var tx = document.getElementById("txBox");
                rx.classList.toggle("rx-on", !!d.rx);
                tx.classList.toggle("tx-on", !!d.tx);

                document.getElementById("rxState").textContent = d.rx ? "идёт" : "нет";
                document.getElementById("txState").textContent = d.tx ? "идёт" : "нет";
            } catch(e) {}
        }

        async function loadTxLimit() {
            try {
                var r = await fetch("/api/tx-limit");
                var d = await r.json();
                markTxLimit(d.limit);
            } catch(e) {}
        }

        function markTxLimit(v) {
            var btns = document.querySelectorAll(".limit-btn");
            for (var i = 0; i < btns.length; i++) {
                btns[i].classList.toggle("active", parseInt(btns[i].getAttribute("data-sec"), 10) === v);
            }
            var st = document.getElementById("limitStatus");
            if (st) st.textContent = "Установлено ограничение: " + v + " сек непрерывной передачи в эфир. При превышении передача прерывается.";
        }

        async function setTxLimit(v) {
            try {
                var r = await fetch("/api/tx-limit", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ limit: v }) });
                var d = await r.json();
                if (!r.ok || d.error) { showToast("Ошибка ограничения: " + (d.error || r.status), true); return; }
                markTxLimit(d.limit);
                showToast("Ограничение передачи: " + d.limit + " сек");
            } catch(e) { showToast("Ошибка сохранения ограничения", true); }
        }

        var csState = { text: "N0CALL", enabled: false, interval: 30, speed: 18, volume: 100, last: null };

        function renderCs() {
            var t = document.getElementById("csText");
            if (t) t.value = csState.text || "";
            var btns = document.querySelectorAll(".cs-int-btn[data-min]");
            for (var i = 0; i < btns.length; i++) btns[i].classList.toggle("active", parseInt(btns[i].getAttribute("data-min"), 10) === csState.interval);
            var sbtns = document.querySelectorAll(".cs-int-btn[data-speed]");
            for (var j = 0; j < sbtns.length; j++) sbtns[j].classList.toggle("active", parseInt(sbtns[j].getAttribute("data-speed"), 10) === csState.speed);
            var b = document.getElementById("csToggleBtn");
            if (b) { b.textContent = csState.enabled ? "ВЫКЛЮЧИТЬ РЕЖИМ" : "ВКЛЮЧИТЬ РЕЖИМ"; b.className = "btn " + (csState.enabled ? "btn-red" : "btn-green"); }
            var vs = document.getElementById("csVolume");
            if (vs) vs.value = csState.volume;
            var vv = document.getElementById("csVolValue");
            if (vv) vv.textContent = csState.volume + "%";
            var st = document.getElementById("csStatus");
            if (st) st.textContent = (csState.enabled ? ("Режим включён: каждые " + csState.interval + " мин, скорость " + csState.speed + " WPM. ") : "Режим выключен. ") + ("Скорость: " + csState.speed + " WPM. ") + (csState.last ? ("Последняя передача: " + String(csState.last).replace("T", " ").substr(0, 19) + ". ") : "") + "Паузы 3 сек до и после передачи.";
        }

        async function loadCallsign() {
            try {
                var r = await fetch("/api/callsign");
                var d = await r.json();
                csState.text = d.text || "N0CALL";
                csState.enabled = !!d.enabled;
                csState.interval = d.interval || 30;
                csState.speed = d.speed || 18;
                csState.volume = (d.volume === undefined || d.volume === null) ? 100 : d.volume;
                csState.last = d.last || null;
                renderCs();
            } catch(e) {}
        }

        async function saveCallsign(patch) {
            try {
                var body = { text: csState.text, enabled: csState.enabled, interval: csState.interval, speed: csState.speed, volume: csState.volume };
                if (patch) for (var k in patch) body[k] = patch[k];
                var r = await fetch("/api/callsign", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
                var d = await r.json();
                if (!r.ok || d.error) { showToast("Ошибка позывного: " + (d.error || r.status), true); return null; }
                csState = { text: d.text, enabled: !!d.enabled, interval: d.interval || 30, speed: d.speed || 18, volume: (d.volume === undefined || d.volume === null) ? 100 : d.volume, last: d.last || null };
                renderCs();
                return d;
            } catch(e) { showToast("Ошибка сохранения позывного", true); return null; }
        }

        async function toggleCsMode() {
            csState.text = document.getElementById("csText").value;
            var d = await saveCallsign({ enabled: !csState.enabled });
            if (d) showToast(d.enabled ? ("Режим передачи позывного включён (каждые " + d.interval + " мин)") : "Режим передачи позывного выключен");
        }

        async function setCsInterval(v) {
            csState.text = document.getElementById("csText").value;
            var d = await saveCallsign({ interval: v });
            if (d) showToast("Позывной каждые " + v + " мин");
        }
        async function setCsSpeed(v) {
            csState.text = document.getElementById("csText").value;
            var d = await saveCallsign({ speed: v });
            if (d) showToast("Скорость передачи позывного: " + v + " WPM");
        }

        var csVolumeTimer = null;
        function onCsVolumeInput(v) {
            csState.text = document.getElementById("csText").value;
            csState.volume = parseInt(v, 10);
            document.getElementById("csVolValue").textContent = csState.volume + "%";
            clearTimeout(csVolumeTimer);
            csVolumeTimer = setTimeout(async function() {
                var d = await saveCallsign({ volume: csState.volume });
                if (d) showToast("Громкость позывного: " + d.volume + "%");
            }, 200);
        }

        async function sendCsNow() {
            csState.text = document.getElementById("csText").value;
            var saved = await saveCallsign({});
            if (!saved) return;
            try {
                var r = await fetch("/api/callsign/send", { method: "POST" });
                var d = await r.json();
                if (!r.ok || d.error) { showToast("Ошибка отправки: " + (d.error || r.status), true); return; }
                if (d.status === "queued") showToast("Эфир занят — позывной передадим после освобождения");
                else showToast("Позывной отправлен в эфир");
            } catch(e) { showToast("Ошибка отправки позывного", true); }
        }

        async function loadSchedule() {
            try {
                var r = await fetch("/api/schedule");
                var d = await r.json();
                document.getElementById("sched1Enabled").checked = !!(d.mode1 && d.mode1.enabled);
                document.getElementById("sched1Time").value = (d.mode1 && d.mode1.time) || "03:00";
                document.getElementById("sched2Enabled").checked = !!(d.mode2 && d.mode2.enabled);
                document.getElementById("sched2Time").value = (d.mode2 && d.mode2.time) || "15:00";
            } catch(e) {}
        }

        async function saveSchedule() {
            try {
                var body = {
                    mode1: { enabled: document.getElementById("sched1Enabled").checked, time: document.getElementById("sched1Time").value },
                    mode2: { enabled: document.getElementById("sched2Enabled").checked, time: document.getElementById("sched2Time").value }
                };
                var r = await fetch("/api/schedule", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
                var d = await r.json();
                if (!r.ok || d.error) { showToast("Ошибка расписания: " + (d.error || r.status), true); return; }
                var parts = [];
                if (d.mode1 && d.mode1.enabled) parts.push("Режим 1: " + d.mode1.time + " МСК");
                if (d.mode2 && d.mode2.enabled) parts.push("Режим 2: " + d.mode2.time + " МСК");
                showToast(parts.length ? ("Расписание: " + parts.join(", ")) : "Расписание выключено");
            } catch(e) { showToast("Ошибка сохранения расписания", true); }
        }

        async function loadLinkInfo() {
            var r = await fetch("/api/link-info");
            var i = await r.json();
            document.getElementById("linkEmail").innerHTML = "Email: " + (i.email || "Неизвестно");
            document.getElementById("footerEmail").innerHTML = i.email || "???";
            document.getElementById("linkCallsign").innerHTML = "Позывной: " + (i.callsign || "???");
            document.getElementById("linkFrequency").innerHTML = i.frequency || "---";
            document.getElementById("linkCity").innerHTML = i.city || "---";
        }

        async function loadConfig() {
            var r = await fetch("/api/config");
            var d = await r.json();
            var sv = d.server + ":" + d.port;
            var s = document.getElementById("server");
            if (sv === "frn.hamcom.ru:9010" || sv === "kavkaz.qrz.ru:10024") s.value = sv;
            updateRooms();
            document.getElementById("network").value = d.network || "Regions";
            document.getElementById("currentNetwork").innerHTML = d.network || "-";
            document.getElementById("linkRoom").innerHTML = d.network || "---";
            document.getElementById("linkPort").innerHTML = d.port || "---";
        }

        async function saveConfig() {
            if (isActionInProgress) return;
            try {
                setButtonsLoading(true);
                var sp = document.getElementById("server").value.split(":");
                var s = sp[0], p = sp[1];
                var r = await fetch("/api/config", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ server: s, port: p, network: document.getElementById("network").value }) });
                var data = await r.json();
                if (data.success) {
                    showToast("Конфигурация сохранена");
                    await loadConfig();
                } else showToast("Ошибка сохранения", true);
            } catch (e) { showToast("Ошибка сохранения", true); }
            finally { setButtonsLoading(false); }
        }

        async function connectFRN() {
            if (isActionInProgress) return;
            try {
                setButtonsLoading(true);
                await saveConfig();
                var r = await fetch("/api/frn/start", { method: "POST" });
                var d = await r.json();
                if (d.status === "started") showToast("FRN запущен");
                else showToast("Ошибка запуска", true);
                await updateStatus();
            } catch (e) { showToast("Ошибка запуска", true); }
            finally { setButtonsLoading(false); }
        }

        async function disconnectFRN() {
            if (isActionInProgress) return;
            try {
                setButtonsLoading(true);
                var r = await fetch("/api/frn/stop", { method: "POST" });
                var d = await r.json();
                if (d.status === "stopped") showToast("FRN остановлен");
                else if (d.status === "error") showToast("Ошибка остановки", true);
                await updateStatus();
            } catch (e) { showToast("Ошибка остановки", true); }
            finally { setButtonsLoading(false); }
        }

        async function restartFRN() {
            if (isActionInProgress) return;
            try {
                setButtonsLoading(true);
                await saveConfig();
                var r = await fetch("/api/frn/restart", { method: "POST" });
                var d = await r.json();
                if (d.status === "restarted") showToast("FRN перезапущен");
                else if (d.status === "error") showToast("Ошибка перезапуска", true);
                setTimeout(updateStatus, 3000);
            } catch (e) { showToast("Ошибка перезапуска", true); }
            finally { setButtonsLoading(false); }
        }

        async function updateStatus() {
            try {
                var r = await fetch("/api/frn/status", { method: "POST" });
                var d = await r.json();
                var l = document.getElementById("statusLed");
                var t = document.getElementById("statusText");
                if (d.running) {
                    l.className = "status-led active";
                    t.textContent = "Подключен";
                } else {
                    l.className = "status-led";
                    t.textContent = "Отключен";
                }
            } catch (e) { console.error(e); }
        }

        document.addEventListener("DOMContentLoaded", function() {
            loadLinkInfo();
            loadConfig();
            loadGpioConfig();
            loadAudio();
            loadSchedule();
            loadTxLimit();
            loadCallsign();
            updateRt();
            setInterval(updateRt, 1000);
            updateStatus();
            initWebSocket();
            setInterval(updateStatus, 5000);
            document.getElementById("spkVolume").addEventListener("input", function() { onAudioInput("speaker"); });
            document.getElementById("micVolume").addEventListener("input", function() { onAudioInput("mic"); });
            document.getElementById("csVolume").addEventListener("input", function() { onCsVolumeInput(this.value); });

        });
    </script>
</body>
</html>
INDEX_HTML_EOF

echo "Установка npm-зависимостей..."
(cd /home/pi/frn-web && npm install --omit=dev --no-audit --no-fund)

# --- Файлы данных (не перезаписываются, если уже есть) ---
[ -f /home/pi/frn-web/data/frn_path.json ] || cat > /home/pi/frn-web/data/frn_path.json <<EOF
{"frn_dir":"$FRN_DIR","frn_binary":"$FRN_BIN","frn_bin_name":"$FRN_BIN_NAME","frn_config":"$FRN_CONFIG"}
EOF
[ -f /home/pi/frn-web/data/gpio_config.json ] || cat > /home/pi/frn-web/data/gpio_config.json <<'EOF'
{
  "rx_gpio2_duration": 0.5,
  "gpio_input_pin": 13,
  "gpio_input_active_level": 1,
  "gpio_input_inactive_level": 0,
  "gpio_process_pin": 14,
  "gpio_output_pin": 2,
  "output_active_level": 1,
  "output_inactive_level": 0,
  "gpio2_active_level": 1
}
EOF
[ -f /home/pi/frn-web/data/audio_config.json ] || cat > /home/pi/frn-web/data/audio_config.json <<'EOF'
{
  "speaker": 57,
  "mic": 79
}
EOF
[ -f /home/pi/frn-web/data/callsign.json ] || cat > /home/pi/frn-web/data/callsign.json <<'EOF'
{
  "text": "N0CALL",
  "enabled": false,
  "interval": 30,
  "speed": 18,
  "volume": 100
}
EOF
[ -f /home/pi/frn-web/data/reboot_schedule.json ] || cat > /home/pi/frn-web/data/reboot_schedule.json <<'EOF'
{
  "mode1": { "enabled": false, "time": "03:00" },
  "mode2": { "enabled": false, "time": "15:00" }
}
EOF
[ -f /home/pi/frn-web/data/tx_limit.json ] || cat > /home/pi/frn-web/data/tx_limit.json <<'EOF'
{
  "limit": 180
}
EOF
chown -R pi:pi /home/pi/frn-web/data /home/pi/frn-web/tmp 2>/dev/null || true

# --- Вспомогательные скрипты ---
sudo tee /usr/local/sbin/frn-tx-callsign.sh > /dev/null <<'TX_EOF'
#!/bin/sh
# Передача позывного в эфир (v5.8.0):
# - правило: если идёт передача в эфир (rx=true или tx=true) — не передаём (exit 3, проверка ?raw=1)
# - после остановки FRN-клиента GPIO21 исчезает из sysfs -> экспортируем заново, direction=out
# - громкость позывного: на время передачи Speaker карты 1 ставится в значение volume из callsign.json
#   (сервер при изменении ползунка во время передачи сразу применяет amixer -c 1 sset Speaker N%),
#   после передачи исходный уровень Speaker восстанавливается
WAV=/home/pi/frn-web/tmp/callsign.wav
GPIO=/sys/class/gpio/gpio21
LOG=/tmp/frn-tx-callsign.log
CFG=/home/pi/frn-web/data/callsign.json
[ -f "$WAV" ] || { echo "NO_WAV"; exit 1; }

RT=$(/usr/bin/curl -s -m 3 'http://localhost/api/rt?raw=1' 2>/dev/null)
case "$RT" in
  *'"rx":true'*|*'"tx":true'*)
    echo "BUSY $RT $(date '+%H:%M:%S')" >> "$LOG"
    echo "CALLSIGN_TX_BUSY"
    exit 3
    ;;
esac

BASE=$(amixer -c 1 sget Speaker 2>/dev/null | grep -o '[0-9]*%' | head -1 | tr -d '%')
[ -n "$BASE" ] || BASE=57
VOL=$(grep -o '"volume"[[:space:]]*:[[:space:]]*[0-9]*' "$CFG" 2>/dev/null | head -1 | sed 's/.*:[[:space:]]*//')
[ -n "$VOL" ] || VOL=100
echo "SPEAKER base=${BASE} callsign_vol=${VOL} $(date '+%H:%M:%S')" >> "$LOG"

systemctl stop frnlink.service
sleep 1

if [ ! -d "$GPIO" ]; then
    echo 21 > /sys/class/gpio/export
    sleep 0.5
fi
echo out > "$GPIO/direction" 2>/dev/null || true
echo 0 > "$GPIO/value"
echo 1 > "$GPIO/value" || { echo "PTT_ON_FAIL $(date '+%H:%M:%S')" >> "$LOG"; amixer -c 1 sset Speaker ${BASE}% >/dev/null 2>&1; systemctl start frnlink.service; exit 1; }
amixer -c 1 sset Speaker ${VOL}% >/dev/null 2>&1
echo "PTT_ON value=$(cat "$GPIO/value") speaker=${VOL}% $(date '+%H:%M:%S')" >> "$LOG"
sleep 3
/usr/bin/aplay -q -D plughw:1,0 "$WAV" 2>> "$LOG"
AP=$?
echo "APLAY rc=$AP $(date '+%H:%M:%S')" >> "$LOG"
sleep 3
echo 0 > "$GPIO/value"
amixer -c 1 sset Speaker ${BASE}% >/dev/null 2>&1
echo "PTT_OFF value=$(cat "$GPIO/value") speaker_restored=${BASE}% $(date '+%H:%M:%S')" >> "$LOG"

systemctl start frnlink.service
echo CALLSIGN_TX_DONE
TX_EOF
sudo chmod 755 /usr/local/sbin/frn-tx-callsign.sh

sudo tee /usr/local/sbin/frn-log-trim.sh > /dev/null <<'TRIM_EOF'
#!/bin/sh
# Круговая запись лога FRN Client: файл не должен превышать 5 000 000 байт.
# При превышении оставляет последние KEEP_LINES строк и перезаписывает файл.
# Демон AFRNClient держит лог с флагом O_APPEND, поэтому перезапись через ">" безопасна.

LOG="${FRN_LOG:-/home/pi/AFRNClient/frnclient.log}"
MAX_BYTES=5000000
KEEP_LINES=20000
TMP="${LOG}.trim.tmp"

[ -f "$LOG" ] || exit 0
size=$(stat -c %s "$LOG" 2>/dev/null) || exit 0

if [ "$size" -le "$MAX_BYTES" ]; then
    exit 0
fi

if tail -n "$KEEP_LINES" "$LOG" > "$TMP" 2>/dev/null && [ -s "$TMP" ]; then
    cat "$TMP" > "$LOG"
    rm -f "$TMP"
    new_size=$(stat -c %s "$LOG")
    logger -t frn-log-trim "frnclient.log trimmed: $size -> $new_size bytes (keep tail $KEEP_LINES lines)"
else
    rm -f "$TMP"
    exit 1
fi
TRIM_EOF
sudo sed -i "s|/home/pi/AFRNClient/frnclient.log|$FRN_DIR/frnclient.log|" /usr/local/sbin/frn-log-trim.sh
sudo chmod 755 /usr/local/sbin/frn-log-trim.sh

echo "*/5 * * * * root /usr/local/sbin/frn-log-trim.sh >/dev/null 2>&1" | sudo tee /etc/cron.d/frn-log-trim > /dev/null
sudo chmod 644 /etc/cron.d/frn-log-trim

# --- sudoers ---
sudo tee /etc/sudoers.d/frn-systemctl > /dev/null <<'SUDO_EOF'
pi ALL=(ALL) NOPASSWD: /usr/bin/systemctl start frnlink.service, /usr/bin/systemctl stop frnlink.service, /usr/bin/systemctl restart frnlink.service
pi ALL=(ALL) NOPASSWD: /usr/sbin/reboot
pi ALL=(ALL) NOPASSWD: /usr/local/sbin/frn-tx-callsign.sh
SUDO_EOF
sudo chmod 440 /etc/sudoers.d/frn-systemctl
sudo visudo -c -f /etc/sudoers.d/frn-systemctl > /dev/null

# --- Юнит frnlink (нативный вместо старого init-скрипта) ---
sudo systemctl stop frnlink.service 2>/dev/null || true
if [ -f /etc/init.d/frnlink ]; then
    sudo update-rc.d frnlink remove >/dev/null 2>&1 || true
    sudo mv /etc/init.d/frnlink /root/frnlink.init.old.$(date +%s) 2>/dev/null || true
fi
sudo tee /etc/systemd/system/frnlink.service > /dev/null <<EOF
[Unit]
Description=FRN Link Client ($FRN_BIN_NAME gateway)
After=network-online.target sound.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$FRN_DIR
ExecStartPre=-/usr/bin/chronyc waitsync 30 0.2
ExecStart=$FRN_BIN run frnconsole.cfg.unix
Restart=always
RestartSec=10
KillMode=process
TimeoutStopSec=15

[Install]
WantedBy=multi-user.target
EOF

# --- Юнит frn-web ---
sudo tee /etc/systemd/system/frn-web.service > /dev/null <<EOF
[Unit]
Description=FRN Web Control v${VERSION}
After=network.target

[Service]
Type=simple
User=pi
Group=pi
AmbientCapabilities=CAP_NET_BIND_SERVICE
WorkingDirectory=/home/pi/frn-web
ExecStart=$NODE_BIN /home/pi/frn-web/server.js
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

# --- rc.local: старые amixer-строки отключаем (громкостью управляет панель) ---
if [ -f /etc/rc.local ] && grep -q '^amixer ' /etc/rc.local; then
    sudo cp /etc/rc.local /root/rc.local.bak.$(date +%s)
    sudo sed -i '/^amixer /s/^/# disabled FRN Web Control: /' /etc/rc.local
fi

# --- Имя хоста link-local (доступ без порта по имени) ---
read -p "Настроить доступ по имени http://link-local/ (имя хоста link-local, LLMNR/mDNS)? [y/N]: " ANS
if [ "$ANS" = "y" ] || [ "$ANS" = "Y" ]; then
    OLDH=$(hostname)
    sudo hostnamectl set-hostname link-local
    if [ -n "$OLDH" ] && [ "$OLDH" != "link-local" ]; then
        sudo sed -i "s/\b$OLDH\b/link-local/g" /etc/hosts
    fi
    grep -q '^127.0.1.1' /etc/hosts || echo '127.0.1.1 link-local' | sudo tee -a /etc/hosts > /dev/null
    sudo sed -i -e 's/^#\?MulticastDNS=.*/MulticastDNS=yes/' -e 's/^#\?LLMNR=.*/LLMNR=yes/' /etc/systemd/resolved.conf
    sudo systemctl restart systemd-resolved || true
    echo -e "${OK} Узел: link-local (LLMNR/mDNS включены)"
fi

# --- Запуск ---
sudo systemctl daemon-reload
sudo systemctl enable frnlink.service 2>/dev/null || true
sudo systemctl start frnlink.service 2>/dev/null || true
sudo systemctl enable frn-web.service 2>/dev/null || true
sudo systemctl restart frn-web.service
sleep 2
echo -n "frn-web: "; systemctl is-active frn-web.service
echo -n "frnlink: "; systemctl is-active frnlink.service

IP=$(hostname -I | awk '{print $1}')
echo ""
echo -e "${GREEN}════════════════════════════════════════════════════════════${NC}"
echo -e "${GREEN} FRN Web Control v${VERSION} установлен${NC}"
echo -e "${GREEN}════════════════════════════════════════════════════════════${NC}"
echo "  Веб-интерфейс: http://$IP:3000/  и  http://$IP/"
echo "  Далее: раздел «Настройки Линка» — сервер и комната; «Звук» — громкость;"
echo "  «Передача позывного Линка» — позывной Морзе."
echo ""
echo -e "${YELLOW}ОБЯЗАТЕЛЬНО:${NC} зарегистрируйте линк у администратора FRN Dmitry RC3M:"
echo "  https://www.frn.su/"
echo "  https://max.ru/join/iwjdWkmSsY3q2nWLnRi8HgDrnCVS-f3Jax572eh3ags"
echo "После регистрации впишите в $FRN_CONFIG свои данные:"
echo "  Callsign=ВАШ_ПОЗЫВНОЙ"
echo "  EMailAddress=ваше_имя_линка"
echo "  Password=ваш_пароль"
echo "и перезапустите: sudo systemctl restart frnlink.service"
echo ""
echo "Проверка: http://$IP/api/status"
