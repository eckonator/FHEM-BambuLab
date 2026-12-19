################################################################################
# $Id: 98_BambuLab.pm 00001 2026-12-19 00:00:00Z markus $
#
# FHEM module for Bambu Lab 3D printers (local MQTT over TLS)
#  - local MQTT over TLS (LAN mode, port 8883, user "bblp" + access code)
#  - status / sensors / HMS / AMS readings (delta updates are merged)
#  - control commands (pause, resume, stop, light, speed, temps, fans, AMS ...)
#  - optional Bambu cloud login, only used to fetch the LAN access code
#  - camera snapshot for P1/A1 series (JPEG stream on port 6000)
#
# Protocol knowledge based on ha-bambulab by greghesp (MIT license)
# https://github.com/greghesp/ha-bambulab
# by Markus Eckert https://github.com/eckonator/
#
# This file is part of fhem.
# Fhem is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 2 of the License, or
# (at your option) any later version.
################################################################################
package main;

use strict;
use warnings;
use DevIo;
use HttpUtils;
use Blocking;
use Time::HiRes qw(gettimeofday);
use POSIX qw(strftime);
use Encode ();

use vars qw(%defs %attr %readyfnlist $init_done $readingFnAttributes);

my $BambuLab_VERSION = "1.0.2";
my $BambuLab_json;

# serial number prefix => model
my %BambuLab_serialModel = (
  '00M' => 'X1C', '00W' => 'X1', '03W' => 'X1E',
  '01S' => 'P1P', '01P' => 'P1S',
  '030' => 'A1MINI', '039' => 'A1',
  '094' => 'H2D',
);

# models without a real chamber temperature sensor
my %BambuLab_noChamber = map { $_ => 1 } qw(P1P P1S A1 A1MINI);

my %BambuLab_speed = (1 => 'silent', 2 => 'standard', 3 => 'sport', 4 => 'ludicrous');
my %BambuLab_speedR = reverse %BambuLab_speed;

my %BambuLab_stage = (
  -1 => 'idle', 0 => 'printing', 1 => 'auto_bed_leveling',
  2 => 'heatbed_preheating', 3 => 'sweeping_xy_mech_mode',
  4 => 'changing_filament', 5 => 'm400_pause',
  6 => 'paused_filament_runout', 7 => 'heating_hotend',
  8 => 'calibrating_extrusion', 9 => 'scanning_bed_surface',
  10 => 'inspecting_first_layer', 11 => 'identifying_build_plate_type',
  12 => 'calibrating_micro_lidar', 13 => 'homing_toolhead',
  14 => 'cleaning_nozzle_tip', 15 => 'checking_extruder_temperature',
  16 => 'paused_user', 17 => 'paused_front_cover_falling',
  18 => 'calibrating_micro_lidar', 19 => 'calibrating_extrusion_flow',
  20 => 'paused_nozzle_temperature_malfunction',
  21 => 'paused_heat_bed_temperature_malfunction',
  22 => 'filament_unloading', 23 => 'paused_skipped_step',
  24 => 'filament_loading', 25 => 'calibrating_motor_noise',
  26 => 'paused_ams_lost', 27 => 'paused_low_fan_speed_heat_break',
  28 => 'paused_chamber_temperature_control_error', 29 => 'cooling_chamber',
  30 => 'paused_user_gcode', 31 => 'motor_noise_showoff',
  32 => 'paused_nozzle_filament_covered_detected', 33 => 'paused_cutter_error',
  34 => 'paused_first_layer_error', 35 => 'paused_nozzle_clog',
  255 => 'idle',
);

##############################################################################
sub BambuLab_Initialize {
  my ($hash) = @_;

  $hash->{DefFn}       = \&BambuLab_Define;
  $hash->{UndefFn}     = \&BambuLab_Undef;
  $hash->{DeleteFn}    = \&BambuLab_Delete;
  $hash->{RenameFn}    = \&BambuLab_Rename;
  $hash->{SetFn}       = \&BambuLab_Set;
  $hash->{GetFn}       = \&BambuLab_Get;
  $hash->{AttrFn}      = \&BambuLab_Attr;
  $hash->{ReadFn}      = \&BambuLab_Read;
  $hash->{ReadyFn}     = \&BambuLab_Ready;
  $hash->{FW_detailFn} = \&BambuLab_DetailFn;

  $hash->{AttrList} =
    "disable:0,1 ".
    "model:P1P,P1S,A1,A1MINI,X1,X1C,X1E,H2D,H2S,P2S ".
    "amsReadings:1,0 ".
    "hmsReadings:1,0 ".
    "pushallInterval ".
    "snapshotPath ".
    "snapshotInterval ".
    "snapshotOnFinish:0,1 ".
    "cloudRegion:global,china ".
    $readingFnAttributes;

  return undef;
}

##############################################################################
# helpers
##############################################################################
sub BambuLab_json {
  return $BambuLab_json if($BambuLab_json);
  if(eval { require JSON; 1 }) {
    $BambuLab_json = JSON->new->utf8(1)->allow_nonref(1)->canonical(1);
  } else {
    require JSON::PP;
    $BambuLab_json = JSON::PP->new->utf8(1)->allow_nonref(1)->canonical(1);
  }
  return $BambuLab_json;
}

# character string -> what readings expect
sub BambuLab_bytes {
  my ($v) = @_;
  return $v if(!defined($v) || $main::unicodeEncoding);
  return utf8::is_utf8($v) ? Encode::encode_utf8($v) : $v;
}

sub BambuLab_mqttStr {
  my ($s) = @_;
  $s = Encode::encode_utf8($s) if(utf8::is_utf8($s));
  return pack("n", length($s)).$s;
}

sub BambuLab_remLen {
  my ($l) = @_;
  my @r;
  do {
    my $b = $l % 128;
    $l = int($l / 128);
    $b |= 0x80 if($l > 0);
    push(@r, $b);
  } while($l > 0);
  return pack("C*", @r);
}

sub BambuLab_secretKey {
  my ($name, $k) = @_;
  return "BambuLab_${name}_$k";
}

sub BambuLab_storeSecret {
  my ($hash, $k, $v) = @_;
  my $err = setKeyValue(BambuLab_secretKey($hash->{NAME}, $k), $v);
  Log3 $hash->{NAME}, 1, "$hash->{NAME}: cannot store $k: $err" if($err);
  return $err;
}

sub BambuLab_readSecret {
  my ($hash, $k) = @_;
  my ($err, $v) = getKeyValue(BambuLab_secretKey($hash->{NAME}, $k));
  return (defined($v) && $v ne '') ? $v : undef;
}

sub BambuLab_model {
  my ($hash) = @_;
  my $m = AttrVal($hash->{NAME}, "model", undef);
  return $m if($m);
  my $p = substr($hash->{SERIAL} // '', 0, 3);
  return $BambuLab_serialModel{$p} // 'unknown';
}

sub BambuLab_isConnected {
  my ($hash) = @_;
  return (($hash->{helper}{mqtt} // '') eq 'connected');
}

sub BambuLab_fanPct {
  my ($raw) = @_;
  return undef if(!defined($raw) || $raw !~ m/^\d+$/);
  return int(($raw / 15 * 100) / 10 + 0.5) * 10;
}

sub BambuLab_round1 {
  my ($v) = @_;
  return undef if(!defined($v) || $v !~ m/^-?[\d.]+(e-?\d+)?$/i);
  return sprintf("%.1f", $v) + 0;
}

sub BambuLab_slotName {
  my ($amsId, $slotId) = @_;
  return chr(65 + $amsId).($slotId + 1);
}

##############################################################################
# define / undef / delete / rename
##############################################################################
sub BambuLab_Define {
  my ($hash, $def) = @_;
  my @a = split(/\s+/, $def);

  return "Usage: define <name> BambuLab <IP|hostname> <serial> [<accessCode>]"
    if(@a < 4 || @a > 5);

  my ($name, undef, $host, $serial, $code) = @a;
  $serial = uc($serial);
  return "BambuLab: invalid serial number '$serial'"
    if($serial !~ m/^[0-9A-Z]{8,24}$/);

  # redefine / modify: drop old connection and timers
  BambuLab_Close($hash) if($hash->{SERIAL});
  RemoveInternalTimer($hash);

  $hash->{HOST}          = $host;
  $hash->{SERIAL}        = $serial;
  $hash->{VERSION}       = $BambuLab_VERSION;
  $hash->{DeviceName}    = "$host:8883";
  $hash->{SSL}           = 1;
  $hash->{sslargs}       = { SSL_verify_mode => 0, SSL_version => 'TLSv1_2' };
  $hash->{nextOpenDelay} = 30;
  $hash->{BUF}           = '';
  $hash->{helper}{st}  //= {};
  $hash->{helper}{seq}   = 0;
  $hash->{helper}{mqtt}  = '';

  if(defined($code) && $code ne '') {
    BambuLab_storeSecret($hash, 'accessCode', $code);
    $hash->{DEF} = "$host $serial";   # keep the secret out of fhem.cfg
  }
  $hash->{MODEL} = BambuLab_model($hash);

  readingsSingleUpdate($hash, 'connection', 'disconnected', 0);

  InternalTimer(gettimeofday() + 1, \&BambuLab_Connect, $hash, 0);
  InternalTimer(gettimeofday() + 10, \&BambuLab_Tick, $hash, 0);
  return undef;
}

sub BambuLab_Undef {
  my ($hash, $arg) = @_;
  RemoveInternalTimer($hash);
  BlockingKill($hash->{helper}{snapCall}) if($hash->{helper}{snapCall});
  delete($hash->{helper}{snapCall});
  BambuLab_Close($hash);
  return undef;
}

sub BambuLab_Delete {
  my ($hash, $name) = @_;
  setKeyValue(BambuLab_secretKey($name, $_), undef) for(qw(accessCode cloudToken));
  return undef;
}

sub BambuLab_Rename {
  my ($new, $old) = @_;
  for my $k (qw(accessCode cloudToken)) {
    my ($err, $v) = getKeyValue(BambuLab_secretKey($old, $k));
    next if(!defined($v));
    setKeyValue(BambuLab_secretKey($new, $k), $v);
    setKeyValue(BambuLab_secretKey($old, $k), undef);
  }
  return undef;
}

##############################################################################
# connection handling
##############################################################################
sub BambuLab_Connect {
  my ($hash) = @_;
  my $name = $hash->{NAME};

  return if(IsDisabled($name));
  if(!defined(BambuLab_readSecret($hash, 'accessCode'))) {
    readingsSingleUpdate($hash, 'state', 'no access code', 1);
    return;
  }
  BambuLab_Close($hash);
  BambuLab_Open($hash, 0);
}

sub BambuLab_Open {
  my ($hash, $reopen) = @_;
  my $name = $hash->{NAME};

  $hash->{BUF} = '';
  $hash->{nextOpenDelay} = $hash->{helper}{authFail} ? 300 : 30;
  $hash->{helper}{mqtt} = 'tcp';
  $hash->{helper}{connectStart} = gettimeofday();
  delete($hash->{DevIoJustClosed});    # else DevIo_OpenDev silently does nothing after a drop

  return DevIo_OpenDev($hash, $reopen, \&BambuLab_DoInit, sub {
    my ($h, $err) = @_;
    if($err) {
      Log3 $name, 4, "$name: connect to $h->{DeviceName} failed: $err";
      $h->{helper}{mqtt} = '';
      readingsSingleUpdate($h, 'lastError', $err, 1)
        if(ReadingsVal($name, 'lastError', '') ne $err);
    }
  });
}

# called about once per second by fhem.pl while disconnected; keep it cheap
# (no getKeyValue here - ReadyFn is only registered after a connect attempt,
# which already required an access code; DevIo honours NEXT_OPEN)
sub BambuLab_Ready {
  my ($hash) = @_;
  return if(IsDisabled($hash->{NAME}));
  return if($hash->{NEXT_OPEN} && gettimeofday() < $hash->{NEXT_OPEN});
  return BambuLab_Open($hash, 1) if(DevIo_getState($hash) eq 'disconnected');
  return undef;
}

# called by DevIo after the TCP/TLS connection is established
sub BambuLab_DoInit {
  my ($hash) = @_;
  my $code = BambuLab_readSecret($hash, 'accessCode') // '';
  my $cid  = sprintf("fhem-bambulab-%08x", int(rand(0xffffffff)));

  my $vh = BambuLab_mqttStr("MQTT").pack("C", 4).    # protocol level 3.1.1
           pack("C", 0x80 | 0x40 | 0x02).            # user, password, clean session
           pack("n", 30);                            # keepalive
  my $pl = BambuLab_mqttStr($cid).BambuLab_mqttStr("bblp").BambuLab_mqttStr($code);

  $hash->{helper}{mqtt}     = 'connecting';
  $hash->{helper}{lastRx}   = gettimeofday();
  $hash->{helper}{lastPing} = gettimeofday();
  $hash->{CLIENTID}         = $cid;
  BambuLab_SendPacket($hash, 0x10, $vh.$pl);
  return undef;
}

# own write instead of DevIo_SimpleWrite: that one logs the data (incl. access code) at verbose 5
sub BambuLab_SendPacket {
  my ($hash, $type, $body) = @_;
  my $dev = $hash->{TCPDev};
  return if(!$dev);
  my $data = pack("C", $type).BambuLab_remLen(length($body)).$body;
  Log3 $hash->{NAME}, 5, sprintf("%s: MQTT send type 0x%02X, %d bytes", $hash->{NAME}, $type, length($data));
  my $off = 0;
  while($off < length($data)) {
    my $n = syswrite($dev, $data, length($data) - $off, $off);
    if(!defined($n)) {
      next if($!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR});
      Log3 $hash->{NAME}, 3, "$hash->{NAME}: MQTT write failed: $!";
      return;
    }
    $off += $n;
  }
}

# explicit close without automatic reconnect (undef, disable, before reconnect)
sub BambuLab_Close {
  my ($hash) = @_;
  if(DevIo_IsOpen($hash)) {
    BambuLab_SendPacket($hash, 0xE0, '') if(BambuLab_isConnected($hash));
    DevIo_CloseDev($hash);
  }
  delete($readyfnlist{"$hash->{NAME}.$hash->{DeviceName}"}) if($hash->{DeviceName});
  delete($hash->{NEXT_OPEN});
  $hash->{helper}{mqtt} = '';
  $hash->{BUF} = '';
  readingsSingleUpdate($hash, 'connection', 'disconnected', 1)
    if(ReadingsVal($hash->{NAME}, 'connection', '') ne 'disconnected');
}

# connection lost or refused: close and let ReadyFn reconnect after $delay s
sub BambuLab_Drop {
  my ($hash, $reason, $delay) = @_;
  my $name = $hash->{NAME};
  Log3 $name, 3, "$name: disconnected".($reason ? " ($reason)" : "");

  BambuLab_SendPacket($hash, 0xE0, '')
    if(DevIo_IsOpen($hash) && BambuLab_isConnected($hash));
  $hash->{helper}{mqtt} = '';
  $hash->{BUF} = '';
  if(defined($hash->{FD})) {
    DevIo_Disconnected($hash);           # closes and registers for ReadyFn
  } else {
    $readyfnlist{"$name.$hash->{DeviceName}"} = $hash;
  }
  $hash->{NEXT_OPEN} = gettimeofday() + ($delay // 10);
  readingsSingleUpdate($hash, 'connection', 'disconnected', 1)
    if(ReadingsVal($name, 'connection', '') ne 'disconnected');
}

##############################################################################
# reading / MQTT parsing
##############################################################################
sub BambuLab_Read {
  my ($hash) = @_;
  my $name = $hash->{NAME};

  my $buf = DevIo_SimpleRead($hash);
  if(!defined($buf)) {                   # DevIo already called DevIo_Disconnected
    BambuLab_Drop($hash, 'connection closed by printer');
    return;
  }
  $hash->{BUF} .= $buf;

  # drain data already decrypted inside the TLS layer (records > 4096 bytes),
  # otherwise select() would not fire again for it
  my $sock = $hash->{TCPDev};
  while($sock && $sock->can('pending') && $sock->pending()) {
    my $more;
    my $n = sysread($sock, $more, 65536);
    last if(!$n);
    $hash->{BUF} .= $more;
  }

  while(1) {
    my $len = length($hash->{BUF});
    last if($len < 2);

    my ($rl, $mul, $pos, $done) = (0, 1, 1, 0);
    while($pos < $len && $pos <= 4) {
      my $b = ord(substr($hash->{BUF}, $pos++, 1));
      $rl += ($b & 0x7f) * $mul;
      $mul *= 128;
      if(!($b & 0x80)) { $done = 1; last; }
    }
    if(!$done) {
      if($pos > 4) {
        Log3 $name, 1, "$name: bogus MQTT data, closing connection";
        BambuLab_Drop($hash, 'bogus data', 30);
        return;
      }
      last; # header incomplete
    }
    last if($len < $pos + $rl);

    my $type = ord(substr($hash->{BUF}, 0, 1));
    my $body = substr($hash->{BUF}, $pos, $rl);
    substr($hash->{BUF}, 0, $pos + $rl) = '';

    BambuLab_HandlePacket($hash, $type, $body);
    last if(!$hash->{helper}{mqtt}); # disconnected while handling
  }
}

sub BambuLab_HandlePacket {
  my ($hash, $type, $body) = @_;
  my $name = $hash->{NAME};
  my $cpt  = $type >> 4;

  $hash->{helper}{lastRx} = gettimeofday();

  if($cpt == 2) {                                         # CONNACK
    my $rc = length($body) >= 2 ? ord(substr($body, 1, 1)) : 255;
    if($rc == 0) {
      delete($hash->{helper}{authFail});
      delete($hash->{helper}{autoFetchTried});
      $hash->{helper}{mqtt} = 'subscribing';
      my $topic = "device/$hash->{SERIAL}/report";
      BambuLab_SendPacket($hash, 0x82,
        pack("n", 1).BambuLab_mqttStr($topic).pack("C", 0));
      Log3 $name, 4, "$name: MQTT connected, subscribing $topic";
    } else {
      my @txt = ('accepted', 'bad protocol', 'bad client id', 'server unavailable',
                 'bad user name or access code', 'not authorized');
      my $msg = "connection refused: ".($txt[$rc] // "error $rc");
      Log3 $name, 1, "$name: $msg";
      readingsSingleUpdate($hash, 'lastError', $msg, 1);
      if($rc == 4 || $rc == 5) {
        $hash->{helper}{authFail} = 1;
        if(defined(BambuLab_readSecret($hash, 'cloudToken')) &&
           !$hash->{helper}{autoFetchTried}) {
          $hash->{helper}{autoFetchTried} = 1;
          Log3 $name, 2, "$name: trying to fetch a new access code from the cloud";
          BambuLab_CloudFetchAccessCode($hash);
        }
      }
      BambuLab_Drop($hash, $msg, $hash->{helper}{authFail} ? 300 : 30);
    }

  } elsif($cpt == 9) {                                    # SUBACK
    $hash->{helper}{mqtt} = 'connected';
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'connection', 'connected');
    readingsBulkUpdate($hash, 'state', 'connected')
      if(ReadingsVal($name, 'state', '') =~ m/^(opened|disconnected|connected|no access code|)$/);
    readingsEndUpdate($hash, 1);
    BambuLab_Publish($hash, { info    => { command => 'get_version' } });
    BambuLab_Publish($hash, { pushing => { command => 'pushall' } });
    $hash->{helper}{lastPushall} = gettimeofday();

  } elsif($cpt == 13) {                                   # PINGRESP
    # nothing to do, lastRx updated

  } elsif($cpt == 3) {                                    # PUBLISH
    my $qos = ($type >> 1) & 3;
    return if(length($body) < 2);
    my $tl = unpack("n", substr($body, 0, 2));
    my $topic = substr($body, 2, $tl);
    my $off = 2 + $tl;
    if($qos) {
      my $pid = unpack("n", substr($body, $off, 2));
      $off += 2;
      BambuLab_SendPacket($hash, 0x40, pack("n", $pid)) if($qos == 1); # PUBACK
    }
    BambuLab_ProcessMessage($hash, $topic, substr($body, $off));

  } else {
    Log3 $name, 4, "$name: ignoring MQTT packet type $cpt";
  }
}

sub BambuLab_Publish {
  my ($hash, $obj) = @_;
  my $name = $hash->{NAME};
  return "$name: not connected to printer" if(!BambuLab_isConnected($hash));

  # every command object gets a sequence id
  for my $k (keys %$obj) {
    $obj->{$k}{sequence_id} = "".($hash->{helper}{seq}++ % 1000000)
      if(ref($obj->{$k}) eq 'HASH' && !defined($obj->{$k}{sequence_id}));
  }
  my $payload = BambuLab_json()->encode($obj);
  my $topic   = "device/$hash->{SERIAL}/request";
  Log3 $name, 4, "$name: publish $payload";
  BambuLab_SendPacket($hash, 0x30, BambuLab_mqttStr($topic).$payload);
  return undef;
}

sub BambuLab_ProcessMessage {
  my ($hash, $topic, $payload) = @_;
  my $name = $hash->{NAME};

  Log3 $name, 5, "$name: received $topic $payload";
  my $data = eval { BambuLab_json()->decode($payload) };
  if(!$data || ref($data) ne 'HASH') {
    Log3 $name, 4, "$name: cannot decode message: ".($@ // 'no object');
    return;
  }
  $hash->{helper}{lastData} = gettimeofday();

  if(ref($data->{print}) eq 'HASH') {
    my $p   = $data->{print};
    my $cmd = $p->{command} // '';
    if($cmd eq 'push_status') {
      if(defined($p->{msg}) && "$p->{msg}" eq '0') {
        $hash->{helper}{st} = $p;           # full status frame
      } else {
        BambuLab_Merge($hash->{helper}{st}, $p);
      }
      BambuLab_UpdateReadings($hash);
    } elsif($cmd ne '') {
      BambuLab_CommandResult($hash, $cmd, $p);
    }
  }

  if(ref($data->{info}) eq 'HASH' && ($data->{info}{command} // '') eq 'get_version') {
    BambuLab_VersionInfo($hash, $data->{info});
  }

  if(ref($data->{system}) eq 'HASH' && ($data->{system}{command} // '') ne '') {
    BambuLab_CommandResult($hash, $data->{system}{command}, $data->{system});
  }
}

sub BambuLab_CommandResult {
  my ($hash, $cmd, $p) = @_;
  return if(!defined($p->{result}) && !defined($p->{reason}));
  my $res = join(' ', grep { defined($_) && $_ ne '' }
                      ($cmd, $p->{result}, $p->{reason}));
  readingsSingleUpdate($hash, 'lastCommandResult', BambuLab_bytes($res), 1);
}

sub BambuLab_VersionInfo {
  my ($hash, $info) = @_;
  return if(ref($info->{module}) ne 'ARRAY');
  readingsBeginUpdate($hash);
  for my $m (@{$info->{module}}) {
    next if(ref($m) ne 'HASH' || !defined($m->{name}) || !defined($m->{sw_ver}));
    if($m->{name} eq 'ota') {
      readingsBulkUpdateIfChanged($hash, 'firmware', $m->{sw_ver});
    } elsif($m->{name} =~ m,^ams/(\d+)$,) {
      readingsBulkUpdateIfChanged($hash, 'ams'.chr(65 + $1).'_firmware', $m->{sw_ver});
    }
  }
  readingsEndUpdate($hash, 1);
}

##############################################################################
# status merging (P1 series sends deltas only)
##############################################################################
sub BambuLab_idKey {
  my ($arr) = @_;
  return undef if(!@$arr);
  for my $k (qw(id node)) {
    return $k if(!grep { ref($_) ne 'HASH' || !defined($_->{$k}) } @$arr);
  }
  return undef;
}

sub BambuLab_Merge {
  my ($dst, $src) = @_;
  for my $k (keys %$src) {
    my $s = $src->{$k};
    my $d = $dst->{$k};
    if(ref($s) eq 'HASH' && ref($d) eq 'HASH') {
      BambuLab_Merge($d, $s);
    } elsif(ref($s) eq 'ARRAY' && ref($d) eq 'ARRAY' &&
            (my $ik = BambuLab_idKey($s)) && BambuLab_idKey($d)) {
      for my $e (@$s) {
        my ($m) = grep { defined($_->{$ik}) && "$_->{$ik}" eq "$e->{$ik}" } @$d;
        if(!$m) {
          push(@$d, $e);
        } elsif(keys(%$e) == 1) {
          %$m = %$e;                         # only the id: element was emptied
        } else {
          BambuLab_Merge($m, $e);
        }
      }
    } else {
      $dst->{$k} = $s;
    }
  }
}

##############################################################################
# readings
##############################################################################
sub BambuLab_UpdateReadings {
  my ($hash) = @_;
  my $name  = $hash->{NAME};
  my $st    = $hash->{helper}{st};
  my $model = BambuLab_model($hash);
  my %r;

  # job / state
  my $gs = lc($st->{gcode_state} // '');
  $gs = 'unknown' if($gs eq '');
  $r{printState} = $gs;
  my $active = ($gs =~ m/^(running|pause|prepare|slicing)$/) ? 1 : 0;

  my $prog = $st->{mc_percent};
  $prog = 0 if($gs =~ m/^(prepare|slicing)$/);
  $r{progress} = $prog if(defined($prog));

  if(defined(my $rem = $st->{mc_remaining_time})) {
    $rem = 0 if(!$active);
    $r{remainingTime}    = $rem;
    $r{remainingTimeHHMM} = sprintf("%d:%02d", int($rem / 60), $rem % 60);
    $r{endTime} = $active && $rem > 0
                ? strftime("%H:%M", localtime(time() + $rem * 60)) : '-';
  }
  $r{layer}       = $st->{layer_num}       if(defined($st->{layer_num}));
  $r{totalLayers} = $st->{total_layer_num} if(defined($st->{total_layer_num}));
  $r{printName}   = $st->{subtask_name}    if(defined($st->{subtask_name}));
  $r{gcodeFile}   = $st->{gcode_file}      if(defined($st->{gcode_file}));
  $r{printType}   = $st->{print_type}      if(defined($st->{print_type}));
  if(defined($st->{gcode_start_time}) && $st->{gcode_start_time} =~ m/^\d+$/ &&
     $st->{gcode_start_time} > 0) {
    $r{startTime} = strftime("%Y-%m-%d %H:%M:%S", localtime($st->{gcode_start_time}));
  }

  if(defined(my $sc = $st->{stg_cur})) {
    $r{stageId} = $sc;
    $r{stage}   = $gs eq 'idle' || $gs eq 'finish' ? 'idle'
                : ($BambuLab_stage{$sc} // "unknown_$sc");
  }

  # temperatures: new firmware packs current/target into one 32 bit value
  my ($bed, $bedT, $noz, $nozT, $cham);
  my $dev = ref($st->{device}) eq 'HASH' ? $st->{device} : {};
  if(defined($dev->{bed}{info}{temp})) {
    my $t = $dev->{bed}{info}{temp};
    ($bed, $bedT) = ($t & 0xFFFF, $t >> 16);
  }
  if(ref($dev->{extruder}{info}) eq 'ARRAY') {
    my ($e) = grep { ref($_) eq 'HASH' && ($_->{id} // 0) == 0 } @{$dev->{extruder}{info}};
    ($noz, $nozT) = ($e->{temp} & 0xFFFF, $e->{temp} >> 16)
      if($e && defined($e->{temp}));
  }
  $cham = $dev->{ctc}{info}{temp} & 0xFFFF if(defined($dev->{ctc}{info}{temp}));

  $bed  //= $st->{bed_temper};
  $bedT //= $st->{bed_target_temper};
  $noz  //= $st->{nozzle_temper};
  $nozT //= $st->{nozzle_target_temper};
  $cham //= $st->{chamber_temper};

  $r{bedTemp}      = BambuLab_round1($bed)  if(defined($bed));
  $r{bedTarget}    = int($bedT)             if(defined($bedT));
  $r{nozzleTemp}   = BambuLab_round1($noz)  if(defined($noz));
  $r{nozzleTarget} = int($nozT)             if(defined($nozT));
  $r{chamberTemp}  = BambuLab_round1($cham)
    if(defined($cham) && !$BambuLab_noChamber{$model});

  # fans
  $r{fanPart}      = BambuLab_fanPct($st->{cooling_fan_speed});
  $r{fanAux}       = BambuLab_fanPct($st->{big_fan1_speed});
  $r{fanChamber}   = BambuLab_fanPct($st->{big_fan2_speed});
  $r{fanHeatbreak} = BambuLab_fanPct($st->{heatbreak_fan_speed});

  # speed
  if(defined($st->{spd_lvl})) {
    $r{speedProfile} = $BambuLab_speed{$st->{spd_lvl}} // "level_$st->{spd_lvl}";
  }
  $r{speedPercent} = $st->{spd_mag} if(defined($st->{spd_mag}));

  # lights
  if(ref($st->{lights_report}) eq 'ARRAY') {
    for my $l (@{$st->{lights_report}}) {
      next if(ref($l) ne 'HASH' || !defined($l->{node}));
      $r{light}     = $l->{mode} if($l->{node} eq 'chamber_light');
      $r{workLight} = $l->{mode} if($l->{node} eq 'work_light');
    }
  }

  # misc
  if(defined($st->{wifi_signal}) && $st->{wifi_signal} =~ m/(-?\d+)/) {
    $r{wifiSignal} = $1;
  }
  $r{nozzleDiameter} = $st->{nozzle_diameter} if(defined($st->{nozzle_diameter}));
  $r{nozzleType}     = $st->{nozzle_type}     if(defined($st->{nozzle_type}));
  $r{sdCard} = $st->{sdcard} ? 'yes' : 'no'   if(exists($st->{sdcard}));
  $r{timelapse} = $st->{ipcam}{timelapse}
    if(ref($st->{ipcam}) eq 'HASH' && defined($st->{ipcam}{timelapse}));

  if(defined(my $pe = $st->{print_error})) {
    $r{printError} = ($pe =~ m/^\d+$/ && $pe > 0)
                   ? sprintf("%04X_%04X", $pe >> 16, $pe & 0xFFFF) : 'none';
  }

  # HMS
  if(ref($st->{hms}) eq 'ARRAY' && AttrVal($name, 'hmsReadings', 1)) {
    my @codes;
    for my $h (@{$st->{hms}}) {
      next if(ref($h) ne 'HASH' || !defined($h->{attr}) || !defined($h->{code}));
      push(@codes, sprintf("%04X_%04X_%04X_%04X",
                           $h->{attr} >> 16, $h->{attr} & 0xFFFF,
                           $h->{code} >> 16, $h->{code} & 0xFFFF));
    }
    $r{hmsCount} = scalar(@codes);
    $r{hmsCodes} = @codes ? join(',', @codes) : 'none';
    $r{hmsUrl}   = @codes
      ? "https://wiki.bambulab.com/en/x1/troubleshooting/hmscode/$codes[0]" : '-';
  }

  # firmware update
  if(ref($st->{upgrade_state}) eq 'HASH') {
    my $u = $st->{upgrade_state};
    $r{firmwareUpdate} = ($u->{new_version_state} // 0) == 1 ? 'available' : 'none'
      if(defined($u->{new_version_state}));
    if(ref($u->{new_ver_list}) eq 'ARRAY') {
      my ($o) = grep { ref($_) eq 'HASH' && ($_->{name} // '') eq 'ota' } @{$u->{new_ver_list}};
      $r{firmwareNew} = $o->{new_ver} if($o && defined($o->{new_ver}));
    }
  }

  # AMS
  BambuLab_AmsReadings($hash, $st, \%r) if(AttrVal($name, 'amsReadings', 1));

  # state
  my $oldState = ReadingsVal($name, 'printState', '');
  $r{state} = $gs eq 'running' && defined($prog) ? "running $prog%" : $gs;

  readingsBeginUpdate($hash);
  for my $k (sort keys %r) {
    next if(!defined($r{$k}));
    readingsBulkUpdateIfChanged($hash, $k, BambuLab_bytes($r{$k}));
  }
  readingsEndUpdate($hash, 1);

  # automatic snapshot when a print ends
  if($oldState ne '' && $oldState ne $gs && $gs =~ m/^(finish|failed)$/ &&
     AttrVal($name, 'snapshotOnFinish', 0)) {
    BambuLab_Snapshot($hash);
  }
}

sub BambuLab_AmsReadings {
  my ($hash, $st, $r) = @_;
  my $ams = ref($st->{ams}) eq 'HASH' ? $st->{ams} : undef;

  if($ams && ref($ams->{ams}) eq 'ARRAY') {
    my @units;
    for my $u (@{$ams->{ams}}) {
      next if(ref($u) ne 'HASH' || !defined($u->{id}) || $u->{id} !~ m/^\d+$/);
      my $p = 'ams'.chr(65 + $u->{id});
      push(@units, chr(65 + $u->{id}));
      $r->{"${p}_humidity"}    = $u->{humidity}     if(defined($u->{humidity}));
      $r->{"${p}_humidityRaw"} = $u->{humidity_raw} if(defined($u->{humidity_raw}));
      $r->{"${p}_temp"}        = BambuLab_round1($u->{temp}) if(defined($u->{temp}));
      next if(ref($u->{tray}) ne 'ARRAY');
      for my $t (@{$u->{tray}}) {
        next if(ref($t) ne 'HASH' || !defined($t->{id}) || $t->{id} !~ m/^\d+$/);
        my $tp = "${p}_slot".($t->{id} + 1);
        my $type = $t->{tray_type} // '';
        if($type eq '') {
          $r->{"${tp}_type"}   = 'empty';
          $r->{"${tp}_color"}  = '-';
          $r->{"${tp}_remain"} = '-';
          $r->{"${tp}_name"}   = '-';
          next;
        }
        $r->{"${tp}_type"}   = $type;
        $r->{"${tp}_color"}  = BambuLab_color($t->{tray_color});
        $r->{"${tp}_remain"} = (defined($t->{remain}) && $t->{remain} >= 0)
                             ? $t->{remain} : 'unknown';
        $r->{"${tp}_name"}   = ($t->{tray_sub_brands} // '') ne ''
                             ? $t->{tray_sub_brands} : $type;
        $r->{"${tp}_tempMin"} = $t->{nozzle_temp_min} if(defined($t->{nozzle_temp_min}));
        $r->{"${tp}_tempMax"} = $t->{nozzle_temp_max} if(defined($t->{nozzle_temp_max}));
        $r->{"${tp}_k"}       = $t->{k}               if(defined($t->{k}));
      }
    }
    $r->{amsUnits} = @units ? join(',', @units) : 'none';
  }

  if($ams && defined($ams->{tray_now}) && $ams->{tray_now} =~ m/^\d+$/) {
    my $n = $ams->{tray_now};
    $r->{activeSlot} = $n == 255 ? 'none'
                     : $n == 254 ? 'ext'
                     : BambuLab_slotName(int($n / 4), $n % 4);
  }

  if(ref($st->{vt_tray}) eq 'HASH') {
    my $t = $st->{vt_tray};
    my $type = $t->{tray_type} // '';
    $r->{ext_type}  = $type eq '' ? 'empty' : $type;
    $r->{ext_color} = $type eq '' ? '-' : BambuLab_color($t->{tray_color});
  }
}

sub BambuLab_color {
  my ($c) = @_;
  return '-' if(!defined($c) || $c !~ m/^([0-9A-Fa-f]{6})/);
  return '#'.uc($1);
}

##############################################################################
# periodic tick: keepalive, watchdog, pushall, snapshots
##############################################################################
sub BambuLab_Tick {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  my $now  = gettimeofday();
  InternalTimer($now + 10, \&BambuLab_Tick, $hash, 0);
  return if(IsDisabled($name));

  my $m = $hash->{helper}{mqtt} // '';
  if($m eq 'connecting' || $m eq 'subscribing') {
    if($now - ($hash->{helper}{lastRx} // $now) > 30) {
      BambuLab_Drop($hash, 'no answer to MQTT connect', 30);
    }
    return;
  }
  return if($m ne 'connected');

  if($now - ($hash->{helper}{lastRx} // $now) > 90) {
    BambuLab_Drop($hash, 'keepalive timeout');
    return;
  }
  if($now - ($hash->{helper}{lastPing} // 0) >= 30) {
    BambuLab_SendPacket($hash, 0xC0, '');   # PINGREQ
    $hash->{helper}{lastPing} = $now;
  }
  if($now - ($hash->{helper}{lastData} // $now) > 60 &&
     $now - ($hash->{helper}{lastStartPush} // 0) > 60) {
    BambuLab_Publish($hash, { pushing => { command => 'start' } });
    $hash->{helper}{lastStartPush} = $now;
  }
  my $pi = AttrVal($name, 'pushallInterval', 0);
  if($pi =~ m/^\d+$/ && $pi > 0 && $now - ($hash->{helper}{lastPushall} // 0) >= $pi) {
    BambuLab_Publish($hash, { pushing => { command => 'pushall' } });
    $hash->{helper}{lastPushall} = $now;
  }
  my $si = AttrVal($name, 'snapshotInterval', 0);
  if($si =~ m/^\d+$/ && $si > 0 &&
     ReadingsVal($name, 'printState', '') =~ m/^(running|pause|prepare)$/ &&
     $now - ($hash->{helper}{lastSnap} // 0) >= $si) {
    BambuLab_Snapshot($hash);
  }
}

##############################################################################
# set / get / attr
##############################################################################
sub BambuLab_AmsSlotList {
  my ($hash) = @_;
  my @slots;
  my $ams = $hash->{helper}{st}{ams};
  if(ref($ams) eq 'HASH' && ref($ams->{ams}) eq 'ARRAY') {
    for my $u (sort { $a->{id} <=> $b->{id} }
               grep { ref($_) eq 'HASH' && defined($_->{id}) && $_->{id} =~ m/^\d+$/ }
               @{$ams->{ams}}) {
      push(@slots, map { BambuLab_slotName($u->{id}, $_) } 0..3);
    }
  }
  @slots = map { "A$_" } 1..4 if(!@slots);
  return join(',', @slots, 'ext');
}

sub BambuLab_Gcode {
  my ($hash, $g) = @_;
  $g .= "\n" if($g !~ m/\n$/);
  return BambuLab_Publish($hash, { print => { command => 'gcode_line', param => $g } });
}

sub BambuLab_Set {
  my ($hash, $name, $cmd, @args) = @_;
  return "\"set $name\" needs at least one argument" if(!defined($cmd));

  my $list =
    "pause:noArg resume:noArg stop:noArg light:on,off ".
    "speed:silent,standard,sport,ludicrous ".
    "bedTemp:slider,0,1,110 nozzleTemp:slider,0,1,300 ".
    "fanPart:slider,0,10,100 fanAux:slider,0,10,100 fanChamber:slider,0,10,100 ".
    "home:noArg gcode:textField-long refresh:noArg reconnect:noArg snapshot:noArg ".
    "amsLoad:".BambuLab_AmsSlotList($hash)." amsUnload:noArg amsRetry:noArg amsDone:noArg ".
    "accessCode cloudLogin cloudCode cloudFetchAccessCode:noArg cloudLogout:noArg";

  my $arg = $args[0];
  my $state = ReadingsVal($name, 'printState', '');

  if($cmd =~ m/^(pause|resume|stop)$/) {
    return BambuLab_Publish($hash, { print => { command => $cmd } });

  } elsif($cmd eq 'light') {
    return "usage: set $name light on|off" if(!defined($arg) || $arg !~ m/^(on|off)$/);
    return BambuLab_Publish($hash, { system => {
      command => 'ledctrl', led_node => 'chamber_light', led_mode => $arg,
      led_on_time => 500, led_off_time => 500, loop_times => 0, interval_time => 0 } });

  } elsif($cmd eq 'speed') {
    my $lvl = defined($arg) ? ($BambuLab_speedR{$arg} // ($arg =~ m/^[1-4]$/ ? $arg : undef)) : undef;
    return "usage: set $name speed silent|standard|sport|ludicrous" if(!$lvl);
    return BambuLab_Publish($hash, { print => { command => 'print_speed', param => "$lvl" } });

  } elsif($cmd eq 'bedTemp' || $cmd eq 'nozzleTemp') {
    my $max = $cmd eq 'bedTemp' ? 120 : 320;
    return "usage: set $name $cmd <0-$max>"
      if(!defined($arg) || $arg !~ m/^\d+$/ || $arg > $max);
    return BambuLab_Gcode($hash, ($cmd eq 'bedTemp' ? 'M140' : 'M104')." S$arg");

  } elsif($cmd =~ m/^fan(Part|Aux|Chamber)$/) {
    my $fan = { Part => 1, Aux => 2, Chamber => 3 }->{$1};  # save $1 before next match
    return "usage: set $name $cmd <0-100>"
      if(!defined($arg) || $arg !~ m/^\d+$/ || $arg > 100);
    return BambuLab_Gcode($hash, "M106 P$fan S".int($arg * 255 / 100 + 0.5));

  } elsif($cmd eq 'home') {
    return "$name: printer is busy ($state), home refused"
      if($state =~ m/^(running|pause|prepare|slicing)$/);
    return BambuLab_Gcode($hash, 'G28');

  } elsif($cmd eq 'gcode') {
    return "usage: set $name gcode <G-code>, separate lines with \\n" if(!@args);
    my $g = join(' ', @args);
    $g =~ s/\\n/\n/g;
    return BambuLab_Gcode($hash, $g);

  } elsif($cmd eq 'refresh') {
    $hash->{helper}{lastPushall} = gettimeofday();
    return BambuLab_Publish($hash, { pushing => { command => 'pushall' } });

  } elsif($cmd eq 'reconnect') {
    delete($hash->{helper}{authFail});
    BambuLab_Connect($hash);
    return undef;

  } elsif($cmd eq 'snapshot') {
    return BambuLab_Snapshot($hash);

  } elsif($cmd eq 'amsLoad') {
    return "usage: set $name amsLoad <".BambuLab_AmsSlotList($hash).">"
      if(!defined($arg) || $arg !~ m/^([A-Da-d][1-4]|ext)$/);
    my ($amsId, $slotId, $target, $temp);
    if(lc($arg) eq 'ext') {
      ($amsId, $slotId, $target) = (255, 0, 254);
      $temp = $hash->{helper}{st}{vt_tray}{nozzle_temp_max};
    } else {
      $amsId  = ord(uc(substr($arg, 0, 1))) - 65;
      $slotId = substr($arg, 1, 1) - 1;
      $target = $amsId * 4 + $slotId;
      $temp   = BambuLab_trayTemp($hash, $amsId, $slotId);
    }
    $temp = 220 if(!defined($temp) || $temp !~ m/^\d+$/ || $temp == 0);
    return BambuLab_Publish($hash, { print => {
      command => 'ams_change_filament', ams_id => $amsId + 0, slot_id => $slotId + 0,
      target => $target + 0, curr_temp => $temp + 0, tar_temp => $temp + 0 } });

  } elsif($cmd eq 'amsUnload') {
    my $temp = ReadingsNum($name, 'nozzleTarget', 0);
    $temp = 220 if($temp < 170);
    return BambuLab_Publish($hash, { print => {
      command => 'ams_change_filament', ams_id => 255, slot_id => 255,
      target => 255, curr_temp => $temp + 0, tar_temp => $temp + 0 } });

  } elsif($cmd eq 'amsRetry' || $cmd eq 'amsDone') {
    return BambuLab_Publish($hash, { print => {
      command => 'ams_control', param => ($cmd eq 'amsRetry' ? 'resume' : 'done') } });

  } elsif($cmd eq 'accessCode') {
    return "usage: set $name accessCode <code>" if(!defined($arg) || $arg !~ m/^\S{4,32}$/);
    BambuLab_storeSecret($hash, 'accessCode', $arg);
    delete($hash->{helper}{authFail});
    BambuLab_Connect($hash);
    return (undef, 1);          # no set event: it would contain the code

  } elsif($cmd eq 'cloudLogin') {
    return "usage: set $name cloudLogin <email> [<password>]" if(!defined($arg));
    BambuLab_CloudLogin($hash, $arg, $args[1]);
    return (undef, 1);          # no set event: it would contain the password

  } elsif($cmd eq 'cloudCode') {
    return "usage: set $name cloudCode <code>" if(!defined($arg) || $arg !~ m/^\d{4,8}$/);
    my $err = BambuLab_CloudCode($hash, $arg);
    return $err if(defined($err));
    return (undef, 1);

  } elsif($cmd eq 'cloudFetchAccessCode') {
    return "$name: not logged in to the cloud, use set $name cloudLogin first"
      if(!defined(BambuLab_readSecret($hash, 'cloudToken')));
    BambuLab_CloudFetchAccessCode($hash);
    return undef;

  } elsif($cmd eq 'cloudLogout') {
    setKeyValue(BambuLab_secretKey($name, 'cloudToken'), undef);
    delete($hash->{helper}{$_}) for(qw(cloudEmail tfaKey));
    BambuLab_CloudStatus($hash, 'logged out');
    return undef;
  }

  return "Unknown argument $cmd, choose one of $list";
}

sub BambuLab_trayTemp {
  my ($hash, $amsId, $slotId) = @_;
  my $ams = $hash->{helper}{st}{ams};
  return undef if(ref($ams) ne 'HASH' || ref($ams->{ams}) ne 'ARRAY');
  my ($u) = grep { ref($_) eq 'HASH' && ($_->{id} // -1) == $amsId } @{$ams->{ams}};
  return undef if(!$u || ref($u->{tray}) ne 'ARRAY');
  my ($t) = grep { ref($_) eq 'HASH' && ($_->{id} // -1) == $slotId } @{$u->{tray}};
  return $t ? $t->{nozzle_temp_max} : undef;
}

sub BambuLab_Get {
  my ($hash, $name, $cmd, @args) = @_;
  my $list = "status:noArg accessCodeStored:noArg";
  return "\"get $name\" needs at least one argument" if(!defined($cmd));

  if($cmd eq 'status') {
    return BambuLab_bytes(JSON::PP->new->pretty(1)->canonical(1)->encode($hash->{helper}{st}))
      if(eval { require JSON::PP; 1 });
    return "JSON::PP missing";
  } elsif($cmd eq 'accessCodeStored') {
    return defined(BambuLab_readSecret($hash, 'accessCode')) ? 'yes' : 'no';
  }
  return "Unknown argument $cmd, choose one of $list";
}

sub BambuLab_Attr {
  my ($type, $name, $attrName, $attrVal) = @_;
  my $hash = $defs{$name};

  if($attrName eq 'disable') {
    if($type eq 'set' && $attrVal) {
      BambuLab_Close($hash);
      readingsSingleUpdate($hash, 'state', 'disabled', 1);
    } elsif($init_done) {
      InternalTimer(gettimeofday() + 1, \&BambuLab_Connect, $hash, 0);
    }
  } elsif($attrName eq 'model') {
    $hash->{MODEL} = $type eq 'set' ? $attrVal : undef;
    $hash->{MODEL} //= do { local $attr{$name}{model}; BambuLab_model($hash) };
  } elsif($attrName =~ m/^(pushallInterval|snapshotInterval)$/ && $type eq 'set') {
    return "$attrName must be a number of seconds" if($attrVal !~ m/^\d+$/);
    return "pushallInterval should be at least 60 seconds (P1 series gets slow otherwise)"
      if($attrName eq 'pushallInterval' && $attrVal > 0 && $attrVal < 60);
    return "snapshotInterval must be at least 10 seconds"
      if($attrName eq 'snapshotInterval' && $attrVal > 0 && $attrVal < 10);
  }
  return undef;
}

##############################################################################
# camera snapshot (P1 / A1 series: TLS JPEG stream on port 6000)
##############################################################################
sub BambuLab_snapshotFile {
  my ($hash) = @_;
  my $dir = AttrVal($hash->{NAME}, 'snapshotPath',
                    AttrVal('global', 'modpath', '.').'/www/snapshots');
  return "$dir/$hash->{NAME}.jpg";
}

sub BambuLab_Snapshot {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  return "$name: snapshot already running" if($hash->{helper}{snapCall});
  return "$name: no access code" if(!defined(BambuLab_readSecret($hash, 'accessCode')));

  $hash->{helper}{lastSnap} = gettimeofday();
  # the access code is read inside the forked child, not passed as argument
  $hash->{helper}{snapCall} = BlockingCall('BambuLab_SnapshotRun', $name,
                                           'BambuLab_SnapshotDone', 25,
                                           'BambuLab_SnapshotAbort', $hash);
  return undef;
}

sub BambuLab_SnapshotRun {
  my ($name) = @_;
  my $hash = $defs{$name};
  return "$name|error|device gone" if(!$hash);

  my $file = BambuLab_snapshotFile($hash);
  my $port = $hash->{helper}{camPort} // 6000;
  my $code = BambuLab_readSecret($hash, 'accessCode') // '';

  my $jpg = eval { BambuLab_GrabFrame($hash->{HOST}, $port, $code, 20) };
  if(!defined($jpg)) {
    my $e = $@ || 'unknown error';
    $e =~ s/[|\r\n]+/ /g;
    $e =~ s/\s+$//;
    return "$name|error|$e";
  }

  my $dir = $file;
  $dir =~ s,/[^/]*$,,;
  if($dir ne $file && !-d $dir) {
    require File::Path;
    eval { File::Path::make_path($dir) };
    return "$name|error|cannot create $dir" if(!-d $dir);
  }
  my $tmp = "$file.tmp$$";
  my $fh;
  return "$name|error|cannot write $tmp: $!" if(!open($fh, '>:raw', $tmp));
  print $fh $jpg;
  close($fh);
  return "$name|error|cannot rename $tmp: $!" if(!rename($tmp, $file));
  return "$name|ok|$file|".length($jpg);
}

sub BambuLab_GrabFrame {
  my ($host, $port, $code, $timeout) = @_;
  require IO::Socket::SSL;

  local $SIG{ALRM} = sub { die "timeout\n" };
  alarm($timeout);
  my $jpg = eval {
    my $s = IO::Socket::SSL->new(
      PeerHost => $host, PeerPort => $port, Timeout => 10,
      SSL_verify_mode => 0, SSL_hostname => '',
    ) or die "cannot connect to camera: ".($IO::Socket::SSL::SSL_ERROR || $!)."\n";

    my $auth = pack("V4", 0x40, 0x3000, 0, 0).pack("a32", "bblp").pack("a32", $code);
    syswrite($s, $auth) == length($auth) or die "cannot send camera auth\n";

    my ($buf, $total) = ('', 0);
    while(1) {
      my $chunk;
      my $n = sysread($s, $chunk, 65536);
      die "camera read error: $!\n" if(!defined($n));
      die($total ? "camera stream closed\n"
                 : "camera closed connection (wrong access code or camera busy?)\n")
        if($n == 0);
      $total += $n;
      $buf .= $chunk;
      while(length($buf) >= 16) {
        my $size = unpack("V", substr($buf, 0, 4));
        die "invalid camera frame header\n" if($size == 0 || $size > 10_000_000);
        last if(length($buf) < 16 + $size);
        my $frame = substr($buf, 16, $size);
        substr($buf, 0, 16 + $size) = '';
        if(substr($frame, 0, 2) eq "\xFF\xD8" && substr($frame, -2) eq "\xFF\xD9") {
          close($s);
          return $frame;
        }
      }
    }
  };
  my $err = $@;
  alarm(0);
  die $err if(!defined($jpg));
  return $jpg;
}

sub BambuLab_SnapshotDone {
  my ($str) = @_;
  my ($name, $status, @rest) = split(/\|/, $str // '');
  my $hash = $defs{$name // ''};
  return if(!$hash);
  delete($hash->{helper}{snapCall});

  readingsBeginUpdate($hash);
  if($status eq 'ok') {
    readingsBulkUpdate($hash, 'snapshotFile', $rest[0]);
    readingsBulkUpdate($hash, 'snapshotSize', $rest[1]);
    readingsBulkUpdate($hash, 'snapshotTime', strftime("%Y-%m-%d %H:%M:%S", localtime()));
    readingsBulkUpdate($hash, 'snapshotState', 'ok');
  } else {
    readingsBulkUpdate($hash, 'snapshotState', "error: ".($rest[0] // 'unknown'));
    Log3 $name, 3, "$name: snapshot failed: ".($rest[0] // 'unknown');
  }
  readingsEndUpdate($hash, 1);
}

sub BambuLab_SnapshotAbort {
  my ($hash, $msg) = @_;
  delete($hash->{helper}{snapCall});
  readingsSingleUpdate($hash, 'snapshotState', 'error: '.($msg // 'timeout'), 1);
}

sub BambuLab_DetailFn {
  my ($FW_wname, $d, $room, $pageHash) = @_;
  my $hash = $defs{$d};
  return '' if(!$hash);
  my $f = ReadingsVal($d, 'snapshotFile', '');
  my $www = AttrVal('global', 'modpath', '.').'/www/';
  return '' if($f eq '' || !-r $f || index($f, $www) != 0);
  my $rel = substr($f, length($www));
  my $t = time();
  return "<div style='margin:8px 0'><img src='$main::FW_ME/$rel?nocache=$t' ".
         "alt='Snapshot $d' style='max-width:640px;width:100%;border-radius:6px'></div>";
}

##############################################################################
# Bambu cloud (only used to fetch the LAN access code)
##############################################################################
sub BambuLab_CloudBase {
  my ($hash, $kind) = @_;
  my $cn = AttrVal($hash->{NAME}, 'cloudRegion', 'global') eq 'china';
  return $kind eq 'api'
    ? ($cn ? 'https://api.bambulab.cn' : 'https://api.bambulab.com')
    : ($cn ? 'https://bambulab.cn'     : 'https://bambulab.com');
}

sub BambuLab_CloudStatus {
  my ($hash, $msg) = @_;
  Log3 $hash->{NAME}, 3, "$hash->{NAME}: cloud: $msg";
  readingsSingleUpdate($hash, 'cloudStatus', BambuLab_bytes($msg), 1);
}

sub BambuLab_CloudRequest {
  my ($hash, $method, $url, $body, $cb, %opt) = @_;
  my @hdr = ("Content-Type: application/json", "Accept: application/json",
             "User-Agent: fhem-bambulab/$BambuLab_VERSION");
  push(@hdr, "Authorization: Bearer $opt{token}") if($opt{token});
  push(@hdr, @{$opt{header}}) if($opt{header});

  my %param = (
    url      => $url,
    method   => $method,
    timeout  => 20,
    header   => join("\r\n", @hdr),
    hash     => $hash,
    loglevel => 5,
    callback => sub {
      my ($p, $err, $data) = @_;
      my $j;
      if(!$err && defined($data) && $data ne '') {
        $j = eval { BambuLab_json()->decode($data) };
      }
      $cb->($p, $err, $j);
    },
  );
  $param{data} = BambuLab_json()->encode($body) if(defined($body));
  HttpUtils_NonblockingGet(\%param);
}

sub BambuLab_CloudErr {
  my ($p, $err, $j) = @_;
  return $err if($err);
  return $j->{message} // $j->{error} // $j->{msg} if(ref($j) eq 'HASH' &&
         ($j->{message} || $j->{error} || $j->{msg}));
  return "HTTP $p->{code}";
}

sub BambuLab_CloudLogin {
  my ($hash, $email, $pw) = @_;
  $hash->{helper}{cloudEmail} = $email;
  delete($hash->{helper}{tfaKey});

  if(!defined($pw) || $pw eq '') {          # Google/Apple account: code login only
    return BambuLab_CloudSendEmailCode($hash);
  }

  BambuLab_CloudStatus($hash, 'logging in');
  BambuLab_CloudRequest($hash, 'POST',
    BambuLab_CloudBase($hash, 'api').'/v1/user-service/user/login',
    { account => $email, password => $pw, apiError => '' },
    sub {
      my ($p, $err, $j) = @_;
      if(!$err && ref($j) eq 'HASH' && $j->{accessToken}) {
        return BambuLab_CloudGotToken($hash, $j->{accessToken});
      }
      my $lt = ref($j) eq 'HASH' ? ($j->{loginType} // '') : '';
      if(!$err && $lt eq 'verifyCode') {
        return BambuLab_CloudSendEmailCode($hash);
      }
      if(!$err && $lt eq 'tfa') {
        $hash->{helper}{tfaKey} = $j->{tfaKey};
        return BambuLab_CloudStatus($hash,
          "2FA code required: set $hash->{NAME} cloudCode <code>");
      }
      BambuLab_CloudStatus($hash, 'login failed: '.BambuLab_CloudErr($p, $err, $j));
    });
}

sub BambuLab_CloudSendEmailCode {
  my ($hash) = @_;
  my $email = $hash->{helper}{cloudEmail};
  BambuLab_CloudRequest($hash, 'POST',
    BambuLab_CloudBase($hash, 'api').'/v1/user-service/user/sendemail/code',
    { email => $email, type => 'codeLogin' },
    sub {
      my ($p, $err, $j) = @_;
      if($err || $p->{code} !~ m/^2\d\d$/) {
        return BambuLab_CloudStatus($hash,
          'requesting email code failed: '.BambuLab_CloudErr($p, $err, $j));
      }
      BambuLab_CloudStatus($hash,
        "email code sent to $email: set $hash->{NAME} cloudCode <code>");
    });
}

sub BambuLab_CloudCode {
  my ($hash, $code) = @_;
  my $name = $hash->{NAME};

  if(my $tfaKey = $hash->{helper}{tfaKey}) {
    my $web = BambuLab_CloudBase($hash, 'web');
    BambuLab_CloudRequest($hash, 'GET', "$web/api/csrf", undef, sub {
      my ($p, $err, $j) = @_;
      my $csrf;
      $csrf = $1 if(($p->{httpheader} // '') =~ m/bbl_csrf_token=([^;\s]+)/);
      return BambuLab_CloudStatus($hash, '2FA failed: no CSRF token ('.
                                  BambuLab_CloudErr($p, $err, $j).')') if(!$csrf);
      BambuLab_CloudRequest($hash, 'POST', "$web/api/sign-in/tfa",
        { tfaKey => $tfaKey, tfaCode => "$code" },
        sub {
          my ($p2, $err2, $j2) = @_;
          my $tok;
          $tok = $1 if(($p2->{httpheader} // '') =~ m/(?:^|\n)Set-Cookie:\s*token=([^;\r\n]+)/i);
          $tok //= $j2->{accessToken} if(ref($j2) eq 'HASH');
          return BambuLab_CloudStatus($hash, '2FA failed: '.
                                      BambuLab_CloudErr($p2, $err2, $j2)) if(!$tok);
          delete($hash->{helper}{tfaKey});
          BambuLab_CloudGotToken($hash, $tok);
        },
        header => ["x-bbl-csrf-token: $csrf", "Cookie: bbl_csrf_token=$csrf"]);
    });
    return undef;
  }

  my $email = $hash->{helper}{cloudEmail};
  return "$name: run set $name cloudLogin <email> [<password>] first" if(!$email);

  BambuLab_CloudRequest($hash, 'POST',
    BambuLab_CloudBase($hash, 'api').'/v1/user-service/user/login',
    { account => $email, code => "$code" },
    sub {
      my ($p, $err, $j) = @_;
      if(!$err && ref($j) eq 'HASH' && $j->{accessToken}) {
        return BambuLab_CloudGotToken($hash, $j->{accessToken});
      }
      my $c = ref($j) eq 'HASH' ? ($j->{code} // '') : '';
      if($c eq '1') {
        BambuLab_CloudStatus($hash, 'code expired, sending a new one');
        return BambuLab_CloudSendEmailCode($hash);
      }
      return BambuLab_CloudStatus($hash, 'code incorrect') if($c eq '2');
      BambuLab_CloudStatus($hash, 'code login failed: '.BambuLab_CloudErr($p, $err, $j));
    });
  return undef;
}

sub BambuLab_CloudGotToken {
  my ($hash, $token) = @_;
  BambuLab_storeSecret($hash, 'cloudToken', $token);
  delete($hash->{helper}{autoFetchTried});
  BambuLab_CloudStatus($hash, 'logged in');
  BambuLab_CloudFetchAccessCode($hash);
}

sub BambuLab_CloudFetchAccessCode {
  my ($hash) = @_;
  my $name  = $hash->{NAME};
  my $token = BambuLab_readSecret($hash, 'cloudToken');
  return BambuLab_CloudStatus($hash, 'not logged in') if(!$token);

  BambuLab_CloudRequest($hash, 'GET',
    BambuLab_CloudBase($hash, 'api').'/v1/iot-service/api/user/bind', undef,
    sub {
      my ($p, $err, $j) = @_;
      if(!$err && ($p->{code} // 0) == 401) {
        return BambuLab_CloudStatus($hash,
          "token expired, run set $name cloudLogin <email> [<password>]");
      }
      if($err || ref($j) ne 'HASH' || ref($j->{devices}) ne 'ARRAY') {
        return BambuLab_CloudStatus($hash,
          'fetching devices failed: '.BambuLab_CloudErr($p, $err, $j));
      }
      my @list;
      my $found;
      for my $d (@{$j->{devices}}) {
        next if(ref($d) ne 'HASH');
        push(@list, sprintf("%s (%s, %s, %s)", $d->{name} // '?', $d->{dev_id} // '?',
                            $d->{dev_product_name} // $d->{dev_model_name} // '?',
                            $d->{online} ? 'online' : 'offline'));
        $found = $d if(uc($d->{dev_id} // '') eq $hash->{SERIAL});
      }
      readingsSingleUpdate($hash, 'cloudDevices',
                           BambuLab_bytes(@list ? join('; ', @list) : 'none'), 1);
      if(!$found) {
        return BambuLab_CloudStatus($hash, "printer $hash->{SERIAL} not found in account");
      }
      my $code = $found->{dev_access_code} // '';
      return BambuLab_CloudStatus($hash, 'cloud returned no access code') if($code eq '');

      readingsSingleUpdate($hash, 'cloudDeviceName', BambuLab_bytes($found->{name} // ''), 1);
      my $old = BambuLab_readSecret($hash, 'accessCode') // '';
      if($old eq $code) {
        BambuLab_CloudStatus($hash, 'access code unchanged');
        return if(BambuLab_isConnected($hash));
      } else {
        BambuLab_storeSecret($hash, 'accessCode', $code);
        BambuLab_CloudStatus($hash, 'access code updated');
      }
      delete($hash->{helper}{authFail});
      BambuLab_Connect($hash);
    },
    token => $token);
}

1;

=pod
=item device
=item summary    Bambu Lab 3D printer (LAN MQTT, AMS, HMS, camera snapshot)
=item summary_DE Bambu Lab 3D-Drucker (LAN-MQTT, AMS, HMS, Kamera-Snapshot)
=begin html

<a id="BambuLab"></a>
<h3>BambuLab</h3>
<ul>
  Connects FHEM to a Bambu Lab 3D printer (developed for the P1S/P1P, other models
  work with model specific limitations) via the local MQTT interface (TLS, port 8883).
  The status is shown as readings, the printer can be controlled and the camera
  picture of P1/A1 printers can be saved as snapshot.<br>
  Control commands require the <b>LAN Only Mode</b> and, on newer firmware,
  the <b>Developer Mode</b> on the printer. Without it only status readings are available.<br>
  Perl modules required: IO::Socket::SSL, JSON or JSON::PP.<br><br>

  <a id="BambuLab-define"></a>
  <b>Define</b>
  <ul>
    <code>define &lt;name&gt; BambuLab &lt;IP&gt; &lt;serial&gt; [&lt;accessCode&gt;]</code><br>
    The serial number and the access code can be found on the printer display
    (Settings &rarr; WLAN / Network). The access code is stored with setKeyValue and
    removed from the definition. Alternatively use <code>set accessCode</code> or fetch it
    from the cloud (<code>set cloudLogin</code>).<br>
    Example: <code>define P1S BambuLab 192.168.178.50 01P00A123456789 12345678</code>
  </ul><br>

  <a id="BambuLab-set"></a>
  <b>Set</b>
  <ul>
    <li><b>pause</b>, <b>resume</b>, <b>stop</b> &ndash; control the current print job</li>
    <li><b>light</b> on|off &ndash; chamber light</li>
    <li><b>speed</b> silent|standard|sport|ludicrous &ndash; print speed profile</li>
    <li><b>bedTemp</b> &lt;&deg;C&gt;, <b>nozzleTemp</b> &lt;&deg;C&gt; &ndash; target temperatures (G-code M140/M104)</li>
    <li><b>fanPart</b>, <b>fanAux</b>, <b>fanChamber</b> &lt;0-100&gt; &ndash; fan speed in percent (M106)</li>
    <li><b>home</b> &ndash; home all axes (refused while printing)</li>
    <li><b>gcode</b> &lt;G-code&gt; &ndash; send G-code, separate lines with <code>\n</code></li>
    <li><b>amsLoad</b> &lt;A1..D4|ext&gt;, <b>amsUnload</b>, <b>amsRetry</b>, <b>amsDone</b> &ndash; AMS filament handling</li>
    <li><b>snapshot</b> &ndash; save the current camera picture (P1/A1 series) to
        <code>www/snapshots/&lt;name&gt;.jpg</code></li>
    <li><b>refresh</b> &ndash; request the full status (pushall)</li>
    <li><b>reconnect</b> &ndash; reconnect to the printer</li>
    <li><b>accessCode</b> &lt;code&gt; &ndash; store a new access code and reconnect</li>
    <li><b>cloudLogin</b> &lt;email&gt; [&lt;password&gt;] &ndash; log in to the Bambu cloud to fetch
        the access code. If an email code or 2FA code is required, the reading
        <code>cloudStatus</code> says so; then use <b>cloudCode</b> &lt;code&gt;.
        The password is not stored, only the token.</li>
    <li><b>cloudFetchAccessCode</b> &ndash; fetch the access code again with the stored token</li>
    <li><b>cloudLogout</b> &ndash; delete the stored cloud token</li>
  </ul><br>

  <a id="BambuLab-get"></a>
  <b>Get</b>
  <ul>
    <li><b>status</b> &ndash; complete merged status from the printer as JSON</li>
    <li><b>accessCodeStored</b> &ndash; yes/no</li>
  </ul><br>

  <a id="BambuLab-attr"></a>
  <b>Attributes</b>
  <ul>
    <li><b>disable</b> 0|1</li>
    <li><b>model</b> &ndash; overrides the model detected from the serial number</li>
    <li><b>amsReadings</b> 0|1 &ndash; create AMS readings (default 1)</li>
    <li><b>hmsReadings</b> 0|1 &ndash; create HMS readings (default 1)</li>
    <li><b>pushallInterval</b> &lt;s&gt; &ndash; request the full status periodically (default 0 = off, min. 60)</li>
    <li><b>snapshotPath</b> &ndash; directory for snapshots (default <code>&lt;modpath&gt;/www/snapshots</code>)</li>
    <li><b>snapshotInterval</b> &lt;s&gt; &ndash; take snapshots periodically while printing (default 0 = off)</li>
    <li><b>snapshotOnFinish</b> 0|1 &ndash; take a snapshot when a print finishes or fails</li>
    <li><b>cloudRegion</b> global|china</li>
    <li><a href="#readingFnAttributes">readingFnAttributes</a></li>
  </ul><br>

  <a id="BambuLab-readings"></a>
  <b>Readings (selection)</b>
  <ul>
    <li>connection, printState, state, progress, remainingTime, remainingTimeHHMM, endTime, layer, totalLayers,
        printName, gcodeFile, stage, stageId, startTime</li>
    <li>nozzleTemp, nozzleTarget, bedTemp, bedTarget, chamberTemp (X1/H2 only)</li>
    <li>fanPart, fanAux, fanChamber, fanHeatbreak (%), speedProfile, speedPercent, light, workLight</li>
    <li>wifiSignal, nozzleDiameter, nozzleType, sdCard, firmware, firmwareUpdate, firmwareNew</li>
    <li>printError, hmsCount, hmsCodes, hmsUrl</li>
    <li>amsUnits, amsX_humidity, amsX_temp, amsX_slotN_type/_color/_remain/_name/_tempMin/_tempMax, activeSlot,
        ext_type, ext_color</li>
    <li>snapshotFile, snapshotTime, snapshotState, cloudStatus, cloudDevices, lastError, lastCommandResult</li>
  </ul>
</ul>

=end html

=begin html_DE

<a id="BambuLab"></a>
<h3>BambuLab</h3>
<ul>
  Bindet einen Bambu Lab 3D-Drucker (entwickelt für P1S/P1P, andere Modelle mit
  Einschränkungen) über die lokale MQTT-Schnittstelle (TLS, Port 8883) in FHEM ein.
  Der Status erscheint als Readings, der Drucker kann gesteuert werden und das
  Kamerabild von P1/A1-Druckern lässt sich als Snapshot speichern.<br>
  Für Steuerbefehle muss am Drucker der <b>LAN-Modus</b> und bei neuer Firmware zusätzlich
  der <b>Entwicklermodus</b> aktiv sein. Ohne diese Modi gibt es nur Status-Readings.<br>
  Benötigte Perl-Module: IO::Socket::SSL, JSON oder JSON::PP.<br><br>

  <a id="BambuLab-define"></a>
  <b>Define</b>
  <ul>
    <code>define &lt;name&gt; BambuLab &lt;IP&gt; &lt;Seriennummer&gt; [&lt;AccessCode&gt;]</code><br>
    Seriennummer und Access Code stehen am Drucker unter Einstellungen &rarr; WLAN bzw. Netzwerk.
    Der Access Code wird per setKeyValue gespeichert und aus der Definition entfernt.
    Alternativ kann er mit <code>set accessCode</code> gesetzt oder aus der Cloud geholt werden
    (<code>set cloudLogin</code>).<br>
    Beispiel: <code>define P1S BambuLab 192.168.178.50 01P00A123456789 12345678</code>
  </ul><br>

  <a id="BambuLab-set"></a>
  <b>Set</b>
  <ul>
    <li><b>pause</b>, <b>resume</b>, <b>stop</b> &ndash; aktuellen Druck steuern</li>
    <li><b>light</b> on|off &ndash; Kammerlicht</li>
    <li><b>speed</b> silent|standard|sport|ludicrous &ndash; Geschwindigkeitsprofil</li>
    <li><b>bedTemp</b> &lt;&deg;C&gt;, <b>nozzleTemp</b> &lt;&deg;C&gt; &ndash; Solltemperaturen (G-Code M140/M104)</li>
    <li><b>fanPart</b>, <b>fanAux</b>, <b>fanChamber</b> &lt;0-100&gt; &ndash; Lüfter in Prozent (M106)</li>
    <li><b>home</b> &ndash; Achsen referenzieren (wird während eines Drucks abgelehnt)</li>
    <li><b>gcode</b> &lt;G-Code&gt; &ndash; G-Code senden, Zeilen mit <code>\n</code> trennen</li>
    <li><b>amsLoad</b> &lt;A1..D4|ext&gt;, <b>amsUnload</b>, <b>amsRetry</b>, <b>amsDone</b> &ndash; AMS-Filamentwechsel</li>
    <li><b>snapshot</b> &ndash; aktuelles Kamerabild (P1/A1) nach <code>www/snapshots/&lt;name&gt;.jpg</code> speichern</li>
    <li><b>refresh</b> &ndash; kompletten Status anfordern (pushall)</li>
    <li><b>reconnect</b> &ndash; Verbindung neu aufbauen</li>
    <li><b>accessCode</b> &lt;Code&gt; &ndash; neuen Access Code speichern und neu verbinden</li>
    <li><b>cloudLogin</b> &lt;E-Mail&gt; [&lt;Passwort&gt;] &ndash; Login in die Bambu-Cloud, um den Access Code zu holen.
        Wird ein E-Mail- oder 2FA-Code verlangt, steht das im Reading <code>cloudStatus</code>;
        dann <b>cloudCode</b> &lt;Code&gt; ausführen. Das Passwort wird nicht gespeichert, nur das Token.</li>
    <li><b>cloudFetchAccessCode</b> &ndash; Access Code mit dem gespeicherten Token erneut holen</li>
    <li><b>cloudLogout</b> &ndash; gespeichertes Cloud-Token löschen</li>
  </ul><br>

  <a id="BambuLab-get"></a>
  <b>Get</b>
  <ul>
    <li><b>status</b> &ndash; kompletter zusammengeführter Druckerstatus als JSON</li>
    <li><b>accessCodeStored</b> &ndash; yes/no</li>
  </ul><br>

  <a id="BambuLab-attr"></a>
  <b>Attribute</b>
  <ul>
    <li><b>disable</b> 0|1</li>
    <li><b>model</b> &ndash; überschreibt das aus der Seriennummer erkannte Modell</li>
    <li><b>amsReadings</b> 0|1 &ndash; AMS-Readings anlegen (Standard 1)</li>
    <li><b>hmsReadings</b> 0|1 &ndash; HMS-Readings anlegen (Standard 1)</li>
    <li><b>pushallInterval</b> &lt;s&gt; &ndash; kompletten Status zyklisch anfordern (Standard 0 = aus, min. 60)</li>
    <li><b>snapshotPath</b> &ndash; Verzeichnis für Snapshots (Standard <code>&lt;modpath&gt;/www/snapshots</code>)</li>
    <li><b>snapshotInterval</b> &lt;s&gt; &ndash; während des Drucks zyklisch Snapshots erstellen (Standard 0 = aus)</li>
    <li><b>snapshotOnFinish</b> 0|1 &ndash; Snapshot, wenn ein Druck fertig ist oder fehlschlägt</li>
    <li><b>cloudRegion</b> global|china</li>
    <li><a href="#readingFnAttributes">readingFnAttributes</a></li>
  </ul><br>

  <a id="BambuLab-readings"></a>
  <b>Readings (Auswahl)</b>
  <ul>
    <li>connection, printState, state, progress, remainingTime, remainingTimeHHMM, endTime, layer, totalLayers,
        printName, gcodeFile, stage, stageId, startTime</li>
    <li>nozzleTemp, nozzleTarget, bedTemp, bedTarget, chamberTemp (nur X1/H2)</li>
    <li>fanPart, fanAux, fanChamber, fanHeatbreak (%), speedProfile, speedPercent, light, workLight</li>
    <li>wifiSignal, nozzleDiameter, nozzleType, sdCard, firmware, firmwareUpdate, firmwareNew</li>
    <li>printError, hmsCount, hmsCodes, hmsUrl</li>
    <li>amsUnits, amsX_humidity, amsX_temp, amsX_slotN_type/_color/_remain/_name/_tempMin/_tempMax, activeSlot,
        ext_type, ext_color</li>
    <li>snapshotFile, snapshotTime, snapshotState, cloudStatus, cloudDevices, lastError, lastCommandResult</li>
  </ul>
</ul>

=end html_DE

=cut
