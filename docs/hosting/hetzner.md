# Deploying Sure on Hetzner Cloud

This guide will help you deploy Sure on a Hetzner Cloud server with Docker Compose, including SSL certificates, security hardening, and automated backups.

## Prerequisites

Before starting, ensure you have:

- A Hetzner Cloud server (recommended: 4GB RAM, 2 CPU cores minimum)
- A domain name pointing to your server's IP address
- SSH access to your server
- Basic familiarity with Linux command line

## Step 1: Server Setup and Security

Connect to your Hetzner server and set up the basic environment:

```bash
# Connect to your server (replace with your server's IP)
ssh root@YOUR_SERVER_IP

# Update the system
apt update && apt upgrade -y

# Install essential packages
apt install -y curl wget git ufw fail2ban

# Install Docker
curl -fsSL https://get.docker.com -o get-docker.sh
sh get-docker.sh

# Install Docker Compose
curl -L "https://github.com/docker/compose/releases/latest/download/docker-compose-$(uname -s)-$(uname -m)" -o /usr/local/bin/docker-compose
chmod +x /usr/local/bin/docker-compose

# Add your user to docker group (replace 'your_username' with your actual username)
# If you are using root, you can skip this step
if [ "$(whoami)" != "root" ]; then
    usermod -aG docker "$(whoami)"
fi

# Configure firewall
ufw allow ssh
ufw allow 80
ufw allow 443
ufw --force enable

# Configure fail2ban for SSH protection
systemctl enable fail2ban
systemctl start fail2ban
```

## Step 2: Create Application Directory

```bash
# Create directory for the application
mkdir -p /opt/sure
cd /opt/sure

# Download the Docker Compose configuration
curl -fsSL -o compose.yml https://github.com/we-promise/sure/releases/latest/download/compose.example.yml
```

## Step 3: Configure Environment Variables

Create the environment file with a secret key and database password unique to your install. Docker Compose does not run commands inside `.env`, so generate the values in your shell. The command does nothing if `.env` already exists, and creates it readable only by you. If you are upgrading an install that is already running, read [Upgrading an install that is already running](docker.md#upgrading-an-install-that-is-already-running-keep-your-secret_key_base) first.

```bash
[ -e .env ] || (umask 077 && cat > .env <<EOF
SECRET_KEY_BASE="$(openssl rand -hex 64)"

# Database configuration
POSTGRES_USER="sure_user"
POSTGRES_PASSWORD="$(openssl rand -hex 32)"
POSTGRES_DB="sure_production"

# Optional: OpenAI integration (add your API key if you want AI features)
# OPENAI_ACCESS_TOKEN="your_openai_api_key_here"
EOF
)
```

If `.env` already existed, open it and check that `SECRET_KEY_BASE` and `POSTGRES_PASSWORD` are long random strings (unless you installed with an earlier version of this guide; see below). It keeps its old permissions; `chmod 600 .env` makes it readable only by you. If it has no non-empty `SECRET_KEY_BASE`: on an install that has already been running, follow [Upgrading an install that is already running](docker.md#upgrading-an-install-that-is-already-running-keep-your-secret_key_base); on a new install that has not started yet, set one as described in [Configure your environment](docker.md#step-3-required-configure-your-environment).

> [!IMPORTANT]
> **Installed with an earlier version of this guide?** It had you type `SECRET_KEY_BASE="$(openssl rand -hex 64)"` into `.env`. Compose does not run that command, so if you pasted that line as-is, your key is that literal text, the same on every install that did so; the same goes for a `POSTGRES_PASSWORD` left as the literal `$(openssl rand -base64 32)`. Do not replace either value in place: your stored credentials (bank connections and similar) and the API keys saved in the app's settings are encrypted with keys derived from `SECRET_KEY_BASE`, and the database was created with that password. Keep them, and move off the public key afterwards as described in [Upgrading an install that is already running](docker.md#upgrading-an-install-that-is-already-running-keep-your-secret_key_base).

**Important Security Notes:**
- Never use the default values from the example file in production
- Keep your `.env` file secure and never commit it to version control
- The `SECRET_KEY_BASE` is critical for Rails security - keep it secret

## Step 4: Set Up Reverse Proxy with SSL

We'll use Nginx as a reverse proxy with Let's Encrypt SSL certificates:

```bash
# Install Nginx and Certbot
apt install -y nginx certbot python3-certbot-nginx

# Create Nginx configuration for your domain
nano /etc/nginx/sites-available/sure
```

Add this Nginx configuration (replace `yourdomain.com` with your actual domain):

```nginx
server {
    listen 80;
    server_name yourdomain.com www.yourdomain.com;

    location / {
        proxy_pass http://localhost:3000;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port $server_port;
    }
}
```

```bash
# Enable the site
ln -s /etc/nginx/sites-available/sure /etc/nginx/sites-enabled/
rm /etc/nginx/sites-enabled/default

# Test Nginx configuration
nginx -t

# Start Nginx
systemctl enable nginx
systemctl start nginx

# Get SSL certificate
certbot --nginx -d yourdomain.com -d www.yourdomain.com
```

## Step 5: Deploy the Application

Now let's deploy the Sure application:

```bash
# Navigate to the application directory
cd /opt/sure

# Pull the latest Docker images
docker compose pull

# Start the application
docker compose up -d

# Check if everything is running
docker compose ps

# View logs to ensure everything started correctly
docker compose logs -f
```

## Step 6: Test the Deployment

Verify your deployment is working:

```bash
# Check if the application is accessible
curl -I https://yourdomain.com

# Check Docker container health
docker compose ps
```

Now you can:

1. **Visit your application**: Go to `https://yourdomain.com` in your browser
2. **Create your admin account**: Click "Create your account" on the login page
3. **Set up your first family**: Follow the onboarding process

### Optional: Disable self-service registration

Once your initial admin account is ready, open **Settings > Self-Hosting > Onboarding** to choose how signups should work:

- **Open**: Anyone can register.
- **Invite-only**: New signups require a valid invite code unless you configure a default family for invite-only onboarding.
- **Closed**: New signups from the registration page are blocked.

In **Invite-only** and **Closed** mode, signing in through SSO only creates a new account for people with a pending invitation. See [OIDC and SSO](oidc.md#33-jit-user-creation).

For single-admin or tightly controlled deployments, set the onboarding mode to **Closed** after the initial setup.

## Step 7: Set Up Automated Backups

The `compose.yml` you downloaded includes a backup service that saves the database, uploaded files and your configuration together, organized by app version. It uses the same image as the app, so there is nothing to install. Start it to take a backup every day:

```bash
cd /opt/sure

# Optional: change the defaults in .env
#   BACKUP_DIR=/opt/sure/backups   (default: ./backups)
#   BACKUP_SCHEDULE="0 2 * * *"     (daily at 02:00 UTC)
#   BACKUP_KEEP_DAYS=7

docker compose --profile backup up -d backup
```

Take a backup by hand at any time, for example before updating:

```bash
docker compose run --rm backup create
docker compose run --rm backup list
```

See [Backups, upgrades and rollbacks](docker.md#backups-upgrades-and-rollbacks) for off-site copies, restoring and rolling back.

## Step 8: Set Up Basic Monitoring

Create a health check script to monitor your application:

```bash
# Install htop for system monitoring
apt install -y htop

# Create a simple health check script
nano /opt/sure/health-check.sh
```

Add this health check script:

```bash
#!/bin/bash
# Check if the application is responding
if curl -f -s https://yourdomain.com > /dev/null; then
    echo "$(date): Application is healthy"
else
    echo "$(date): Application is down - restarting"
    cd /opt/sure
    docker compose restart web worker
fi
```

```bash
# Make health check executable
chmod +x /opt/sure/health-check.sh

# Add to crontab to run every 5 minutes
crontab -e
```

Add this line:
```bash
*/5 * * * * /opt/sure/health-check.sh >> /var/log/sure-health.log 2>&1
```

## Maintenance Commands

Here are the essential commands for maintaining your deployment:

### Update the application:
```bash
cd /opt/sure
docker compose run --rm backup create
docker compose pull web worker
docker compose up -d
```

### View logs:
```bash
# All services
docker compose logs -f

# Specific service
docker compose logs -f web
docker compose logs -f worker
docker compose logs -f db
```

### Restart services:
```bash
# Restart all services
docker compose restart

# Restart specific service
docker compose restart web
```

### Check system resources:
```bash
# Docker resource usage
docker stats

# System resources
htop
df -h
```

### Restore from backup:
On the same server (for example to undo an upgrade):
```bash
cd /opt/sure
docker compose run --rm backup list
docker compose stop web worker
docker compose run --rm backup restore <version>/<backup>   # or "latest"
# Set SURE_IMAGE_TAG in .env to the version printed by restore, then:
docker compose up -d
```

On a new server, copy the backup folder over and run its `restore.sh` instead. It brings back the backup's `.env`, including `SECRET_KEY_BASE`, without which encrypted data can't be read:
```bash
sh /path/to/<backup>/restore.sh
```

## Security Features

Your deployment includes several security measures:

1. **Firewall**: Only ports 22 (SSH), 80 (HTTP), and 443 (HTTPS) are open
2. **Fail2ban**: Protects against brute force attacks on SSH
3. **SSL/TLS**: Automatic HTTPS with Let's Encrypt certificates
4. **Environment variables**: Sensitive data stored securely in `.env` file
5. **Non-root containers**: Application runs as non-root user
6. **Regular updates**: Keep your system and Docker images updated

## Troubleshooting

### Common Issues and Solutions

**Application won't start:**
```bash
# Check logs for errors
docker compose logs -f

# Check if ports are available
netstat -tulpn | grep :3000
```

**Database connection issues:**
```bash
# Check database container
docker compose logs db

# Test database connection
docker compose exec db psql -U sure_user -d sure_production -c "SELECT 1;"
```

**SSL certificate issues:**
```bash
# Renew certificates
certbot renew --dry-run

# Check certificate status
certbot certificates
```

**Out of disk space:**
```bash
# Check disk usage
df -h

# Clean up Docker images
docker system prune -a

# Clean up old scheduled backups (backups you took by hand are kept)
cd /opt/sure && docker compose run --rm backup prune
```

**Application is slow:**
```bash
# Check system resources
htop
docker stats

# Check if containers are healthy
docker compose ps
```

## Performance Optimization

For better performance on Hetzner Cloud:

1. **Use SSD storage**: Hetzner Cloud provides NVMe SSD storage by default
2. **Choose appropriate server size**: 
   - Minimum: CX21 (2 vCPU, 4GB RAM)
   - Recommended: CX31 (2 vCPU, 8GB RAM) for multiple users
3. **Enable swap** (if needed):
   ```bash
   fallocate -l 2G /swapfile
   chmod 600 /swapfile
   mkswap /swapfile
   swapon /swapfile
   echo '/swapfile none swap sw 0 0' >> /etc/fstab
   ```

## Backup Strategy

Your backup strategy includes:

1. **Daily automated backups** of the database, uploaded files and configuration, organized by app version
2. **7-day retention** of scheduled backups; backups you take by hand are kept
3. **Backup directory** at `./backups` (or `BACKUP_DIR`)
4. **Logging** of backup operations (`docker compose logs backup`)

Consider additional backup options:
- **Off-site backups**: Set `BACKUP_DESTINATION` to copy each backup to S3, Google Cloud, etc. via rclone (see `.env.example`)
- **Database replication**: Set up PostgreSQL streaming replication
- **Snapshot backups**: Use Hetzner Cloud snapshots for full system backups

## Next Steps

After successful deployment:

1. **Create your admin account** at `https://yourdomain.com`
2. **Set up your first family** in the application
3. **Configure bank connections** (if using Plaid integration)
4. **Set up additional users** as needed
5. **Monitor your deployment** using the health check logs

## Support

If you encounter issues:

1. Check the [troubleshooting section](#troubleshooting) above
2. Review the application logs: `docker compose logs -f`
3. Check system resources: `htop` and `df -h`
4. Open a discussion in our [GitHub repository](https://github.com/we-promise/sure/discussions)

## Security Reminders

- Keep your server updated: `apt update && apt upgrade`
- Monitor your logs regularly: `docker compose logs backup` and `/var/log/sure-health.log`
- Use strong passwords for all accounts
- Consider setting up SSH key authentication instead of password authentication
- Regularly review your firewall rules: `ufw status`
- Monitor your SSL certificate expiration: `certbot certificates`
