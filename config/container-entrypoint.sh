#!/bin/sh
umask 077
exec bundle exec puma -p 4567 -e production "$@"
