# 9Router Installer

**One-command installer & auto-updater for [9Router](https://github.com/decolua/9router) on any Ubuntu/Debian VPS.**

## ⚡ Install

```bash
curl -fsSL https://raw.githubusercontent.com/xpersian/9Router-Installer/main/9router-npm-script.sh -o 9router-npm-script.sh
sudo bash 9router-npm-script.sh
```

The first run asks for an admin password (press Enter to auto-generate one), the port (default `20128`) and the public URL, then installs everything. After that, use `sudo 9router ...` (see below). Re-running the script later shows a menu; choosing **1** does a full rebuild with your saved config and asks nothing.

> Download first, then run — don't pipe straight into `bash`. That way you can read the script before it runs as root.

## ✨ What it does

- Installs/updates the latest **Node.js 22.x** (resolves NodeSource/apt conflicts, fixes broken npm installs) and any missing basics (`curl`, `git`, `openssl`)
- Clones and builds 9Router from source into `/opt/9router` (data: `/var/lib/9router`, mode `700`)
- Auto-generates secure secrets (`JWT_SECRET`, `API_KEY_SECRET`, `MACHINE_ID_SALT`); `.env` and `ecosystem.config.js` are `chmod 600`
- Runs it with **PM2** as root (auto-start on reboot), binds `0.0.0.0`, opens the port in **ufw**
- Detects the server's public IP and sets `BASE_URL` / `NEXT_PUBLIC_BASE_URL`
- **Daily auto-update** (04:45, enabled on first install) — it only rebuilds when upstream has new commits, and if a build fails the previous working build is restored. Log: `/var/log/9router-update.log` (rotated weekly)
- Creates a 2–4 GB temporary swap on low-RAM VPSes so the build never OOMs; it is removed afterwards, even if the build fails
- Works around 9Router's hardcoded `--port 20127` by launching `custom-server.js` directly with your chosen port
- Keeps any extra keys you add to `/opt/9router/.env` (e.g. `HTTP_PROXY`, `AUTH_COOKIE_SECURE`) across updates

## 🧰 After install

```bash
sudo 9router                  # menu: Install/Update (full rebuild) | Uninstall
sudo 9router update           # pull latest; rebuild only if there are new commits
sudo 9router update --force   # rebuild even if nothing changed
sudo 9router --auto-update    # enable the daily auto-update
sudo 9router --no-auto-update # disable the daily auto-update (stays disabled across updates)
```

```bash
pm2 status        # status
pm2 logs 9router  # logs
pm2 restart 9router
```

> `update` resets `/opt/9router` to the latest upstream commit, so manual edits to tracked source files there are overwritten. Your `.env` and data are untouched.

## 🔒 Security notes

- The dashboard is served over **plain HTTP**. For internet use, put it behind an HTTPS reverse proxy (Caddy / nginx) and set `AUTH_COOKIE_SECURE=true` in `/opt/9router/.env`.
- Auto-update builds the latest upstream `main` automatically. If you prefer to review changes first, run `sudo 9router --no-auto-update` and update manually.
- Admin password: 8+ characters from letters, digits and `@ # % ^ & * _ + = . , : ; ! ? ~ / -`.

## 🗑 Uninstall

```bash
sudo 9router uninstall
```

Stops the app and removes `/opt/9router`, the cron job and (after confirmation) the data directory.

## Requirements

- An Ubuntu/Debian VPS with root/sudo access
- If your VPS sits behind a cloud firewall (Hetzner/AWS/GCP/Oracle), open your chosen TCP port there too

---

# 🇮🇷 فارسی

**نصب و آپدیت خودکار 9Router با یک دستور، روی هر VPS اوبونتو/دبیان.**

## ⚡ نصب

```bash
curl -fsSL https://raw.githubusercontent.com/xpersian/9Router-Installer/main/9router-npm-script.sh -o 9router-npm-script.sh
sudo bash 9router-npm-script.sh
```

- **اجرای اول:** پسورد ادمین (با Enter خالی، پسورد تصادفی ساخته می‌شود)، پورت (پیش‌فرض `20128`) و آدرس عمومی را می‌پرسد و همه‌چیز را نصب می‌کند (Node.js، بیلد، PM2، فایروال، آپدیت خودکار روزانه)
- **بعد از آن:** از دستور `sudo 9router ...` استفاده کنید (پایین‌تر توضیح داده شده). اجرای دوباره‌ی اسکریپت یک منو نشان می‌دهد؛ با انتخاب **1** بدون هیچ سوالی و با تنظیمات ذخیره‌شده یک بیلد کامل انجام می‌شود

> اول دانلود کنید و بعد اجرا کنید؛ مستقیم داخل `bash` پایپ نکنید تا قبل از اجرا با دسترسی root بتوانید اسکریپت را بخوانید.

## ✨ امکانات

- نصب/ارتقای خودکار آخرین نسخه Node.js 22.x، حل تعارض‌های npm در اوبونتو و نصب ابزارهای پایه‌ی لازم (`curl`، `git`، `openssl`)
- بیلد از سورس در `/opt/9router` و دیتا در `/var/lib/9router` (با دسترسی `700`)
- تولید خودکار secretهای امن (`JWT_SECRET`, `API_KEY_SECRET`, `MACHINE_ID_SALT`)؛ فایل‌های `.env` و `ecosystem.config.js` با دسترسی `600` ساخته می‌شوند
- اجرا با PM2 به‌صورت root (استارت خودکار بعد از ریبوت)، اتصال به `0.0.0.0` و باز کردن پورت در ufw
- تشخیص خودکار IP عمومی سرور و تنظیم `BASE_URL` و `NEXT_PUBLIC_BASE_URL`
- **آپدیت خودکار روزانه** (ساعت 4:45، در نصب اول فعال می‌شود) — فقط وقتی کامیت جدید در پروژه‌ی اصلی باشد بیلد می‌کند و اگر بیلد خطا بدهد، نسخه‌ی سالم قبلی برمی‌گردد. لاگ: `/var/log/9router-update.log` (هفتگی چرخش می‌شود)
- ساخت swap موقت ۲ تا ۴ گیگ روی سرورهای کم‌رم برای جلوگیری از خطای Out of Memory هنگام بیلد؛ بعد از بیلد (حتی اگر بیلد خطا بدهد) حذف می‌شود
- رفع مشکل پورت هاردکد 20127 خود پروژه (اجرای مستقیم `custom-server.js` با پورت انتخابی شما)
- کلیدهایی که خودتان به `/opt/9router/.env` اضافه کنید (مثل `HTTP_PROXY` یا `AUTH_COOKIE_SECURE`) با آپدیت پاک نمی‌شوند

## 🧰 دستورات بعد از نصب

```bash
sudo 9router                  # منو: نصب/آپدیت (بیلد کامل) | حذف
sudo 9router update           # آپدیت: فقط اگر کامیت جدید باشد بیلد می‌کند
sudo 9router update --force   # بیلد اجباری حتی اگر تغییری نباشد
sudo 9router --auto-update    # روشن کردن آپدیت خودکار
sudo 9router --no-auto-update # خاموش کردن آپدیت خودکار (بعد از آپدیت‌های دستی دوباره روشن نمی‌شود)
```

```bash
pm2 status        # وضعیت
pm2 logs 9router  # لاگ‌ها
pm2 restart 9router
```

> دستور `update` پوشه‌ی `/opt/9router` را روی آخرین کامیت پروژه‌ی اصلی ریست می‌کند؛ پس تغییرات دستی روی فایل‌های سورس آن‌جا پاک می‌شوند. فایل `.env` و دیتای شما دست‌نخورده می‌ماند.

## 🔒 نکات امنیتی

- داشبورد روی **HTTP ساده** سرو می‌شود. برای استفاده‌ی اینترنتی آن را پشت یک reverse proxy با HTTPS (مثل Caddy یا nginx) بگذارید و در `/opt/9router/.env` مقدار `AUTH_COOKIE_SECURE=true` را تنظیم کنید.
- آپدیت خودکار، آخرین نسخه‌ی `main` پروژه‌ی اصلی را خودکار بیلد می‌کند. اگر ترجیح می‌دهید قبل از اعمال تغییرات را بررسی کنید، `sudo 9router --no-auto-update` را بزنید و دستی آپدیت کنید.
- پسورد ادمین: حداقل ۸ کاراکتر از حروف، اعداد و `@ # % ^ & * _ + = . , : ; ! ? ~ / -`.

## 🗑 حذف

```bash
sudo 9router uninstall
```

اپ را متوقف می‌کند و پوشه برنامه، cron آپدیت خودکار و (در صورت تأیید) دیتای `/var/lib/9router` را پاک می‌کند.

## پیش‌نیازها

- سرور Ubuntu/Debian با دسترسی root/sudo
- اگر سرورتان پشت فایروال کلود است (Hetzner/AWS/GCP/Oracle)، پورت TCP انتخابی را آنجا هم باز کنید

---

Made for the [9Router](https://github.com/decolua/9router) community
