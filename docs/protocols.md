---
title: Протоколы Enodia — AmneziaWG, Xray (VLESS), Hysteria2, TrustTunnel, WARP, ByeDPI, Zapret на роутере Xiaomi
description: >-
  Какие протоколы VPN и обхода блокировок поддерживает Enodia на роутерах Xiaomi, какой нужен сервер и что выбрать:
  AmneziaWG, Xray (VLESS, Reality), Hysteria2, TrustTunnel, WARP, ByeDPI и Zapret.
---

# Протоколы

В разделе «Роутер» → «Компоненты» выберите нужные протоколы. Роутер скачает программы после подтверждения.
Кроме основного VPN можно настроить до 12 дополнительных выходов. Сколько из них можно запустить одновременно,
зависит от свободной памяти.

| Протокол | Нужен свой сервер | Для чего |
|---|---|---|
| [AmneziaWG](#amneziawg) | свой сервер или готовое подключение | VPN на основе WireGuard |
| [Xray](#xray) | да | VLESS, Reality и другие — когда AmneziaWG режут |
| [Hysteria2](#hysteria2) | да | Быстрый протокол поверх QUIC |
| [TrustTunnel](#trusttunnel) | да | Свой сервер поверх HTTP/2 или HTTP/3 |
| [WARP](#warp) | нет | Бесплатный выход Cloudflare, роутер получает его сам |
| [WARP через MASQUE](#masque) | нет | Отдельный вариант WARP через HTTP/2 или HTTP/3 |
| [Proton VPN Free](faq.md#proton) | нет | Подключение с файлом WireGuard из аккаунта Proton |
| [Бесплатные серверы](faq.md#free-servers) | нет | Чужие серверы из открытого списка, через Xray |
| [ByeDPI](#byedpi) | нет | Обход блокировок без сервера |
| [Zapret](#zapret) | нет | Обход блокировок без сервера прямо в ядре роутера |

## AmneziaWG { #amneziawg }

[AmneziaWG](https://github.com/amnezia-vpn/amneziawg-go) основан на WireGuard и меняет вид его трафика. Подойдёт
файл `.conf` или ссылка `vpn://` из AmneziaVPN, подписка, в том числе от 3x-ui, или [ключ Amnezia Premium](faq.md#premium).

## Xray (VLESS, Reality) { #xray }

[Xray-core](https://github.com/XTLS/Xray-core): VLESS (в том числе Reality), VMess, Trojan, Shadowsocks. Серверы
добавляются ссылкой, подпиской или файлом. Подписки обновляются по расписанию. Ссылки VLESS и Trojan с XHTTP
сохраняют дополнительные настройки. «Полная проверка» открывает пробное соединение через каждый сервер.

## Hysteria2 { #hysteria2 }

[Hysteria2](https://github.com/apernet/hysteria) работает поверх QUIC (UDP).
Сервер добавляется ссылкой `hysteria2://` или подпиской.

## TrustTunnel { #trusttunnel }

[TrustTunnel](https://github.com/TrustTunnel/TrustTunnelClient) работает поверх HTTP/2 или HTTP/3. Сервер добавляется
ссылкой `tt://` или экспортированным файлом конфигурации.

## WARP { #warp }

Роутер регистрирует бесплатный WARP от Cloudflare через AmneziaWG. Его можно использовать как отдельный выход или
подключить через него свой сервер AmneziaWG, Xray, Hysteria2 или TrustTunnel.

На экране «WARP от Cloudflare» режим «Самый быстрый» сравнивает доступные адреса по скорости загрузки. Если замеры
не показали достаточного выигрыша, текущий адрес останется. Поиск можно остановить. Для WARP+ на этом же экране есть
поле для ключа лицензии.

## WARP через MASQUE { #masque }

«WARP · MASQUE» подключается к Cloudflare через HTTP/2 или HTTP/3. Установите его в «Роутер» → «Компоненты» и откройте
«WARP от Cloudflare» в «Серверы и конфиги». Он может работать как основной VPN или как дополнительный выход. Если сделать его
основным, выход с той же регистрацией временно приостановится.

## ByeDPI { #byedpi }

[ByeDPI](https://github.com/hufrea/byedpi) меняет то, как роутер отправляет первые пакеты соединения. Его можно
попробовать для отдельных сайтов и сервисов без VPN-сервера.

## Zapret { #zapret }

[Zapret](https://github.com/bol-van/zapret) делает то же, что ByeDPI, но в ядре роутера (NFQUEUE) и умеет больше
приёмов. Проверен на [BE7000](routers/be7000.md) и на [AX3600](routers/ax3600.md) со стоковой прошивкой 1.1.21 (там
компонент приносит пакет поддержки ядра). На других моделях и прошивках Zapret требует отдельной проверки.

!!! tip "Что выбрать"
    Есть свой сервер — начните с **AmneziaWG**. Режут и его — добавьте **Xray (VLESS, Reality)** как запасной.
    Сервера нет — попробуйте **WARP**, [Proton VPN Free](faq.md#proton) и **ByeDPI**/**Zapret**.
