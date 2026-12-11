# shellcheck shell=sh
# Homebrew and the account's npm globals on the login PATH. A fresh account
# has no dotfiles, so the image supplies the paths its first-boot unit fills.
if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
  eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
fi
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) PATH="$HOME/.local/bin:$PATH" ;;
esac
export PATH
