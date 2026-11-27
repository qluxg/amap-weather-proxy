#!/usr/bin/env bash
# ============================================================
# amap-weather-proxy 一键安装脚本
# 作用：在你的云服务器上部署一个"高德天气格式"的适配接口，
#       数据源使用 Open-Meteo（免费、无需 key）。
# 默认端口 8006（对齐你原来的 /api/tianqi 服务）
# 默认只内置 371324（山东省临沂市兰陵县），可自行扩展。
# 支持：Debian / Ubuntu / CentOS / Rocky / Alma (systemd)
# 用法：sudo bash install.sh
#       sudo PORT=8006 PROXY_KEY=你的密钥 bash install.sh
# ============================================================
set -euo pipefail

APP_DIR=/opt/amap-weather-proxy
APP_USER=weatherproxy
SERVICE_NAME=amap-weather-proxy
PORT="${PORT:-8006}"
PROXY_KEY="${PROXY_KEY:-}"

echo "==> amap-weather-proxy 一键安装"

if [[ $EUID -ne 0 ]]; then
  echo "请用 root 或 sudo 运行：sudo bash install.sh" >&2
  exit 1
fi

# ---------- 1. 安装 Node.js (>=18) ----------
need_node=1
if command -v node >/dev/null 2>&1; then
  major="$(node -v | sed 's/^v//' | cut -d. -f1)"
  if [[ "$major" =~ ^[0-9]+$ ]] && (( major >= 18 )); then
    need_node=0
    echo "==> 已检测到 Node.js $(node -v)，跳过安装"
  fi
fi

if (( need_node )); then
  echo "==> 安装 Node.js 20"
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update
    apt-get install -y curl ca-certificates
    curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
    apt-get install -y nodejs
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y curl ca-certificates
    curl -fsSL https://rpm.nodesource.com/setup_20.x | bash -
    dnf install -y nodejs
  elif command -v yum >/dev/null 2>&1; then
    yum install -y curl ca-certificates
    curl -fsSL https://rpm.nodesource.com/setup_20.x | bash -
    yum install -y nodejs
  else
    echo "未识别的包管理器，请手动安装 Node.js >= 18 后重跑本脚本" >&2
    exit 1
  fi
fi

# ---------- 2. 创建运行用户 ----------
if ! id -u "$APP_USER" >/dev/null 2>&1; then
  useradd -r -s /usr/sbin/nologin "$APP_USER" || true
fi

mkdir -p "$APP_DIR"

# ---------- 3. 写入服务代码 ----------
cat > "$APP_DIR/server.js" <<'JSEOF'
'use strict';

const http = require('http');

const PORT = Number(process.env.PORT || 8006);
const PROXY_KEY = process.env.PROXY_KEY || '';
const CACHE_TTL_MS = Number(process.env.CACHE_TTL_MS || 10 * 60 * 1000);
const RATE_LIMIT_PER_MIN = Number(process.env.RATE_LIMIT_PER_MIN || 60);
const FETCH_TIMEOUT_MS = Number(process.env.FETCH_TIMEOUT_MS || 20000);
const FETCH_RETRIES = Number(process.env.FETCH_RETRIES || 2);
const UPSTREAM_BASE = process.env.UPSTREAM_BASE || 'https://api.open-meteo.com';

// ---------- 城市映射表：adcode -> 经纬度 ----------
// 需要支持更多城市时，按同样格式往下加即可。
const CITY_MAP = {
  '371324': {
    province: '山东省',
    provinceShort: '山东',
    city: '兰陵县',
    adcode: '371324',
    latitude: 34.858235,
    longitude: 118.070912,
  },
};

// WMO weather_code -> 中文天气现象
const WMO_TEXT = {
  0: '晴', 1: '晴', 2: '多云', 3: '阴',
  45: '雾', 48: '雾',
  51: '毛毛雨', 53: '毛毛雨', 55: '毛毛雨', 56: '冻毛毛雨', 57: '冻毛毛雨',
  61: '小雨', 63: '中雨', 65: '大雨', 66: '冻雨', 67: '冻雨',
  71: '小雪', 73: '中雪', 75: '大雪', 77: '雪',
  80: '阵雨', 81: '阵雨', 82: '暴雨',
  85: '阵雪', 86: '阵雪',
  95: '雷阵雨', 96: '雷阵雨伴冰雹', 99: '雷阵雨伴冰雹',
};

const cache = new Map();
const rateBuckets = new Map();

function ok(extra) {
  return Object.assign({ status: '1', count: '1', info: 'OK', infocode: '10000' }, extra);
}

function fail(info, infocode) {
  return { status: '0', count: '0', info, infocode };
}

function send(res, httpCode, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(httpCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Data-Source': 'Weather data by Open-Meteo.com (CC BY 4.0)',
  });
  res.end(body);
}

function rateOk(ip) {
  const now = Date.now();
  const bucket = rateBuckets.get(ip);
  if (!bucket || now - bucket.start > 60000) {
    rateBuckets.set(ip, { start: now, count: 1 });
    return true;
  }
  bucket.count += 1;
  return bucket.count <= RATE_LIMIT_PER_MIN;
}

function weatherText(code) {
  return WMO_TEXT[code] || '未知';
}

function windDirection(deg) {
  if (deg == null || isNaN(deg)) return '无持续风向';
  const dirs = ['北', '东北', '东', '东南', '南', '西南', '西', '西北'];
  return dirs[Math.round(deg / 45) % 8];
}

// km/h -> 蒲福风力等级（高德风格文案）
function windPower(kmh) {
  if (kmh == null || isNaN(kmh)) return '≤3';
  const thresholds = [1, 6, 12, 20, 29, 39, 50, 62, 75, 89, 103, 118];
  let level = 0;
  while (level < thresholds.length && kmh >= thresholds[level]) level += 1;
  return level <= 3 ? '≤3' : String(level);
}

function formatTime(iso) {
  if (!iso) return '';
  const t = iso.replace('T', ' ');
  return t.length === 16 ? `${t}:00` : t;
}

function modeValue(arr) {
  const count = new Map();
  let best = null;
  let bestCount = 0;
  for (const v of arr) {
    const c = (count.get(v) || 0) + 1;
    count.set(v, c);
    if (c > bestCount) { bestCount = c; best = v; }
  }
  return best;
}

async function fetchJson(url, timeoutMs) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const resp = await fetch(url, { signal: controller.signal });
    if (!resp.ok) throw new Error(`Open-Meteo HTTP ${resp.status}`);
    return await resp.json();
  } finally {
    clearTimeout(timer);
  }
}

async function fetchOpenMeteo(cityInfo, extensions) {
  const params = new URLSearchParams({
    latitude: String(cityInfo.latitude),
    longitude: String(cityInfo.longitude),
    current: 'temperature_2m,relative_humidity_2m,weather_code,wind_speed_10m,wind_direction_10m',
    timezone: 'Asia/Shanghai',
    wind_speed_unit: 'kmh',
  });
  if (extensions === 'all') {
    params.set('hourly', 'weather_code,is_day');
    params.set('daily', 'weather_code,temperature_2m_max,temperature_2m_min,wind_speed_10m_max,wind_direction_10m_dominant');
    params.set('forecast_days', '4');
  }
  const url = `${UPSTREAM_BASE}/v1/forecast?${params.toString()}`;
  let lastErr = null;
  for (let attempt = 0; attempt <= FETCH_RETRIES; attempt += 1) {
    try {
      return await fetchJson(url, FETCH_TIMEOUT_MS);
    } catch (err) {
      lastErr = err;
      if (attempt < FETCH_RETRIES) {
        await new Promise((resolve) => setTimeout(resolve, 1000 * (attempt + 1)));
      }
    }
  }
  throw lastErr;
}

function buildLive(cityInfo, data) {
  const c = data.current || {};
  return {
    province: cityInfo.province,
    city: cityInfo.city,
    adcode: cityInfo.adcode,
    weather: weatherText(c.weather_code),
    temperature: c.temperature_2m == null ? '' : String(Math.round(c.temperature_2m)),
    winddirection: windDirection(c.wind_direction_10m),
    windpower: windPower(c.wind_speed_10m),
    humidity: c.relative_humidity_2m == null ? '' : String(Math.round(c.relative_humidity_2m)),
    reporttime: formatTime(c.time),
  };
}

// 兼容你原来的 /api/tianqi 返回格式（code/message/data + float 字段）
function buildTianqi(cityInfo, data) {
  const c = data.current || {};
  const t = c.temperature_2m;
  const h = c.relative_humidity_2m;
  return {
    code: 200,
    message: 'success',
    data: {
      province: cityInfo.provinceShort || cityInfo.province,
      city: cityInfo.city,
      adcode: cityInfo.adcode,
      weather: weatherText(c.weather_code),
      temperature: t == null ? '' : String(Math.round(t)),
      winddirection: windDirection(c.wind_direction_10m),
      windpower: windPower(c.wind_speed_10m),
      humidity: h == null ? '' : String(Math.round(h)),
      reporttime: formatTime(c.time),
      temperature_float: t == null ? '' : Number(t).toFixed(1),
      humidity_float: h == null ? '' : Number(h).toFixed(1),
    },
  };
}

function buildForecast(cityInfo, data) {
  const daily = data.daily || {};
  const hourly = data.hourly || { time: [], weather_code: [], is_day: [] };
  const times = daily.time || [];
  const casts = times.map((dateStr, i) => {
    const dayCodes = [];
    const nightCodes = [];
    for (let h = 0; h < hourly.time.length; h += 1) {
      if (!hourly.time[h].startsWith(dateStr)) continue;
      if (hourly.is_day[h] === 1) dayCodes.push(hourly.weather_code[h]);
      else nightCodes.push(hourly.weather_code[h]);
    }
    const dayCode = dayCodes.length ? modeValue(dayCodes) : (daily.weather_code || [])[i];
    const nightCode = nightCodes.length ? modeValue(nightCodes) : (daily.weather_code || [])[i];
    const week = String(new Date(`${dateStr}T00:00:00+08:00`).getDay());
    const maxT = (daily.temperature_2m_max || [])[i];
    const minT = (daily.temperature_2m_min || [])[i];
    const windDir = (daily.wind_direction_10m_dominant || [])[i];
    const windMax = (daily.wind_speed_10m_max || [])[i];
    return {
      date: dateStr,
      week,
      dayweather: weatherText(dayCode),
      nightweather: weatherText(nightCode),
      daytemp: maxT == null ? '' : String(Math.round(maxT)),
      nighttemp: minT == null ? '' : String(Math.round(minT)),
      daywind: windDirection(windDir),
      nightwind: windDirection(windDir),
      daypower: windPower(windMax),
      nightpower: windPower(windMax),
    };
  });
  const reporttime = formatTime(((data.current || {}).time) || '');
  return {
    city: cityInfo.city,
    adcode: cityInfo.adcode,
    province: cityInfo.province,
    reporttime,
    casts,
  };
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost');
  const isTianqi = url.pathname === '/api/tianqi';
  try {
    if (url.pathname === '/healthz') {
      return send(res, 200, { status: '1', info: 'OK' });
    }
    const isAmap = url.pathname === '/v3/weather/weatherInfo';
    if (!isTianqi && !isAmap) {
      return send(res, 404, fail('NOT_FOUND', '404'));
    }

    const ip = req.socket.remoteAddress || 'unknown';
    if (!rateOk(ip)) {
      if (isTianqi) return send(res, 200, { code: 429, message: '访问过于频繁', data: null });
      return send(res, 200, fail('单位时间内访问过于频繁', '10004'));
    }

    const q = url.searchParams;
    if (PROXY_KEY && q.get('key') !== PROXY_KEY) {
      if (isTianqi) return send(res, 200, { code: 401, message: 'INVALID_USER_KEY', data: null });
      return send(res, 200, fail('INVALID_USER_KEY', '10001'));
    }

    const cityCode = q.get('city') || '371324';
    const cityInfo = CITY_MAP[cityCode];
    if (!cityInfo) {
      if (isTianqi) return send(res, 200, { code: 400, message: '不支持的城市 adcode', data: null });
      return send(res, 200, fail('不支持的城市 adcode（当前仅支持 371324）', '20000'));
    }

    const extensions = (q.get('extensions') || 'base').toLowerCase();
    const cacheKey = `${url.pathname}:${cityCode}:${extensions}`;
    const hit = cache.get(cacheKey);
    if (hit && Date.now() - hit.time < CACHE_TTL_MS) {
      return send(res, 200, hit.payload);
    }

    const data = await fetchOpenMeteo(cityInfo, extensions);
    let payload;
    if (isTianqi) {
      payload = buildTianqi(cityInfo, data);
    } else {
      payload = extensions === 'all'
        ? ok({ forecasts: [buildForecast(cityInfo, data)] })
        : ok({ lives: [buildLive(cityInfo, data)] });
    }

    cache.set(cacheKey, { time: Date.now(), payload });
    return send(res, 200, payload);
  } catch (err) {
    if (isTianqi) {
      return send(res, 200, { code: 500, message: `SERVICE_UNAVAILABLE: ${String((err && err.message) || err)}`, data: null });
    }
    return send(res, 200, fail(`SERVICE_UNAVAILABLE: ${String((err && err.message) || err)}`, '30000'));
  }
});

server.listen(PORT, '0.0.0.0', () => {
  console.log(`amap-weather-proxy listening on 0.0.0.0:${PORT}`);
  if (!PROXY_KEY) {
    console.log('警告：未设置 PROXY_KEY，接口对公网无鉴权，建议尽快配置。');
  }
});
JSEOF

# ---------- 4. 写入环境变量（含访问密钥） ----------
if [[ ! -f "$APP_DIR/.env" ]]; then
  if [[ -z "$PROXY_KEY" ]]; then
    if command -v openssl >/dev/null 2>&1; then
      PROXY_KEY="$(openssl rand -hex 16)"
    else
      PROXY_KEY="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    fi
  fi
  cat > "$APP_DIR/.env" <<ENVEOF
PORT=$PORT
PROXY_KEY=$PROXY_KEY
ENVEOF
else
  echo "==> 已存在 $APP_DIR/.env，保留原有配置"
fi

chmod 600 "$APP_DIR/.env"
chown -R "$APP_USER":"$APP_USER" "$APP_DIR" 2>/dev/null || chown -R "$APP_USER" "$APP_DIR"

# ---------- 5. 注册 systemd 服务 ----------
NODE_BIN="$(command -v node)"
cat > "/etc/systemd/system/$SERVICE_NAME.service" <<UNITEOF
[Unit]
Description=AMap-compatible weather proxy (Open-Meteo backend)
After=network.target

[Service]
Type=simple
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$APP_DIR
EnvironmentFile=$APP_DIR/.env
ExecStart=$NODE_BIN $APP_DIR/server.js
Restart=always
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
UNITEOF

systemctl daemon-reload
systemctl enable --now "$SERVICE_NAME"

# ---------- 6. 防火墙放行 ----------
PORT_NOW="$(grep -E '^PORT=' "$APP_DIR/.env" | cut -d= -f2)"
if command -v ufw >/dev/null 2>&1; then
  ufw allow "${PORT_NOW}/tcp" >/dev/null 2>&1 || true
fi
if command -v firewall-cmd >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="${PORT_NOW}/tcp" >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
fi

KEY_NOW="$(grep -E '^PROXY_KEY=' "$APP_DIR/.env" | cut -d= -f2)"

echo ""
echo "============================================================"
echo " 安装完成！服务已通过 systemd 启动并设置开机自启。"
echo "------------------------------------------------------------"
echo " 服务状态:  systemctl status $SERVICE_NAME"
echo " 查看日志:  journalctl -u $SERVICE_NAME -f"
echo " 重启服务:  systemctl restart $SERVICE_NAME"
echo "------------------------------------------------------------"
echo " 你的接口密钥 PROXY_KEY: $KEY_NOW"
echo " 请妥善保管，勿使用已泄露的旧高德 Key。"
echo "------------------------------------------------------------"
echo " 本机测试（与你原 /api/tianqi 完全同格式）："
echo "   curl \"http://127.0.0.1:${PORT_NOW}/api/tianqi?key=${KEY_NOW}\""
echo " 外网调用（把 IP 换成你的公网 IP 或域名）："
echo "   http://你的公网IP:${PORT_NOW}/api/tianqi?key=${KEY_NOW}"
echo " 高德标准格式（可选）："
echo "   http://你的公网IP:${PORT_NOW}/v3/weather/weatherInfo?city=371324&key=${KEY_NOW}"
echo " 天气预报（当天+未来3天）："
echo "   http://你的公网IP:${PORT_NOW}/v3/weather/weatherInfo?city=371324&extensions=all&key=${KEY_NOW}"
echo "============================================================"
