# amap-weather-proxy

高德天气格式的天气代理服务。默认数据源为**腾讯天气**（国内直连、免 Key），失败时自动回退 **Open-Meteo**（欧美节点，适合海外服务器）。
部署后，客户端无需改动解析逻辑即可从高德天气 API 迁移过来。

内置城市：`371324` 山东省临沂市兰陵县（可在 `server.js` 的 `CITY_MAP` 中扩展）。

## 一键安装（Ubuntu / Debian / CentOS / Rocky / Alma）

```bash
curl -fsSL https://raw.githubusercontent.com/qluxg/amap-weather-proxy/main/install.sh | sudo bash
```

自定义端口和访问密钥：

```bash
curl -fsSL https://raw.githubusercontent.com/qluxg/amap-weather-proxy/main/install.sh | sudo PORT=8006 PROXY_KEY=你的密钥 bash
```

脚本会自动完成：安装 Node.js 20 → 部署服务到 `/opt/amap-weather-proxy` → 生成随机访问密钥 → 注册 systemd 开机自启 → 放行防火墙端口。

## 接口

### 1. `/api/tianqi`（与原自建接口同格式）

```bash
# 默认城市（兰陵县）
curl "http://服务器IP:8006/api/tianqi?key=你的PROXY_KEY"

# 按城市查询：路径带拼音/中文/adcode 均可
curl "http://服务器IP:8006/api/tianqi/lanlingxian?key=你的PROXY_KEY"
curl "http://服务器IP:8006/api/tianqi/bengbushi?key=你的PROXY_KEY"
curl "http://服务器IP:8006/api/tianqi/兰陵县?key=你的PROXY_KEY"

# 或者用 city 参数
curl "http://服务器IP:8006/api/tianqi?city=bengbushi&key=你的PROXY_KEY"
```

目前内置城市：

| 城市 | adcode | 可用别名 |
|------|--------|----------|
| 兰陵县（山东临沂） | 371324 | lanlingxian、lanling、llx、兰陵、兰陵县 |
| 蚌埠市（安徽） | 340300 | bengbushi、bengbu、bangbushi、bangbu、bbs、蚌埠、蚌埠市 |
| 张店区（山东淄博） | 370303 | zhangdianqu、zhangdian、zdq、张店、张店区 |

添加新城市：编辑 `server.js` 顶部的 `CITY_LIST`，照格式加一条（经纬度用于 Open-Meteo 兜底源，txProvince/txCity/txCounty 用于腾讯源），然后 `systemctl restart amap-weather-proxy`。

返回示例：

```json
{
  "code": 200,
  "message": "success",
  "data": {
    "province": "山东",
    "city": "兰陵县",
    "adcode": "371324",
    "weather": "晴",
    "temperature": "14",
    "winddirection": "西南",
    "windpower": "≤3",
    "humidity": "72",
    "reporttime": "2026-11-26 17:00:00",
    "temperature_float": "13.6",
    "humidity_float": "72.0"
  }
}
```

### 2. `/v3/weather/weatherInfo`（高德 Web 服务标准格式）

```bash
# 实况
curl "http://服务器IP:8006/v3/weather/weatherInfo?city=371324&key=你的PROXY_KEY"
# 预报（当天 + 未来 3 天）
curl "http://服务器IP:8006/v3/weather/weatherInfo?city=371324&extensions=all&key=你的PROXY_KEY"
```

## 管理命令

```bash
systemctl status amap-weather-proxy     # 查看状态
journalctl -u amap-weather-proxy -f     # 查看日志
systemctl restart amap-weather-proxy    # 重启
```

配置文件在 `/opt/amap-weather-proxy/.env`（`PORT`、`PROXY_KEY`），改完重启服务生效。

## 说明

- 实况缓存 10 分钟，单 IP 每分钟限 60 次
- 数据源可用环境变量切换：`.env` 里加 `PROVIDER=tencent`（只用腾讯）、`PROVIDER=openmeteo`（只用 Open-Meteo）或 `PROVIDER=auto`（默认，腾讯优先、失败自动回退）
- 腾讯天气接口为网页版公开接口，国内服务器直连稳定；海外服务器建议 `PROVIDER=openmeteo`
- 使用 Open-Meteo 数据时需按 CC BY 4.0 署名 `Weather data by Open-Meteo.com`
- 正式上线建议在前面套 Nginx + HTTPS
