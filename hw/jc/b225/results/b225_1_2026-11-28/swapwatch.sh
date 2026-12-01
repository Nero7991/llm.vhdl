#!/bin/bash
# system swap watchdog for the IP-hard rerun (coordinator ruling 2026-11-28): kill the
# unit if system swap in use grows by more than 12 GB over its start value
B=/mnt/storage/fk33_builds/b225_1_2026-11-28
U=$(cat $B/unit).service
S0=$(free -m | awk '/Swap/{print $3}')
echo "$(date +%H:%M:%S) start swap_used_MB=$S0 unit=$U" >> $B/swapwatch.log
while systemctl --user is-active --quiet $U; do
  s=$(free -m | awk '/Swap/{print $3}'); a=$(free -m | awk '/Mem/{print $7}')
  echo "$(date +%H:%M:%S) swap_used_MB=$s avail_MB=$a" >> $B/swapwatch.log
  if [ $((s - S0)) -gt 12288 ]; then
    echo "$(date +%H:%M:%S) SWAPWATCH KILL: swap grew $((s - S0)) MB" >> $B/swapwatch.log
    systemctl --user stop $U; exit 1
  fi
  sleep 180
done
echo "$(date +%H:%M:%S) unit ended" >> $B/swapwatch.log
