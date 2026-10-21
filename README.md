# puma-dev-proxy

## Installation

### puma-dev

Install `puma-dev`:

   ```bash
   brew install puma/puma/puma-dev
   sudo puma-dev -setup
   puma-dev -install
   ```

### overmind

Install `overmind`:

   ```bash
   brew install tmux
   brew install overmind
   ```

### puma-dev-proxy

Install puma-dev-proxy

   ```bash
   git clone https://github.com/trongrg/puma-dev-proxy /path/to/code/folder/.puma-dev-proxy
   ln -sfn /path/to/code/folder/.puma-dev-proxy ~/.puma-dev-local
   ```

In each project, create a Procfile

```Procfile
node: npm run start -- --port $PORT
php: php -t public -S 127.0.0.1:$PORT
rails: bin/rails s --port $PORT --binding 127.0.0.1
```
