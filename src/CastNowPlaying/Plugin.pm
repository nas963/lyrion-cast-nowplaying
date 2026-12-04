package Plugins::CastNowPlaying::Plugin;

# Shows the now-playing screen of an LMS player on Cast screens (Chromecast, Google TV, Android TV
# boxes, TVs with Cast built in). Cast protocol and mDNS are pure Perl on the LMS event loop, so the
# plugin runs on any LMS platform without helper programs.
#
# prefs plugin.castnowplaying:
#   devices     { castId => { enabled => 0|1, player => 'mac', name => 'friendly name' } }
#   idleMinutes  close the receiver after the player has been paused/stopped this long (0 = never)

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use JSON::PP ();
use Time::HiRes ();

use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Network;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::CastNowPlaying::CD;
use Plugins::CastNowPlaying::Device;
use Plugins::CastNowPlaying::Discovery;
use Plugins::CastNowPlaying::MDNS;
use Plugins::CastNowPlaying::VU;

use constant RESYNC_EVERY => 20;     # s, re-send position while playing (corrects drift)
use constant DEBOUNCE     => 0.3;    # s

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.castnowplaying',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_CASTNOWPLAYING',
});

my $prefs = preferences('plugin.castnowplaying');

my %DEV;        # castId => Device (enabled devices only)
my %IDLE_AT;    # player mac => time when it stopped playing

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);

	$prefs->init({ devices => {}, idleMinutes => 10 });

	if (main::WEBUI) {
		require Plugins::CastNowPlaying::Settings;
		Plugins::CastNowPlaying::Settings->new;
	}

	Plugins::CastNowPlaying::Discovery->start(\&_seen);
	reconfigure();

	Slim::Control::Request::subscribe(\&_onEvent,
		[[ 'playlist', 'play', 'pause', 'stop', 'mode', 'time', 'power', 'client', 'mixer' ]]);
	# the Waveform plugin reports when a track's waveform is written: screens playing that track get it right away
	Slim::Control::Request::subscribe(\&_onWave, [ ['waveform'], ['ready'] ]);

	# castnowplaying toggle: turns the Cast screens that follow this player on or off
	Slim::Control::Request::addDispatch([ 'castnowplaying', 'toggle' ], [ 1, 0, 0, \&_cliToggle ]);
	# castnowplaying vustat: VU level delay on each screen (as the receiver measures it)
	Slim::Control::Request::addDispatch([ 'castnowplaying', 'vustat' ], [ 0, 1, 0, \&_cliVuStat ]);
}

# Material Skin (if installed) gets a "Cast screen: on" or "Cast screen: off" item in the player menu.
# Two items, each listing the players in that state; Material reads them once per page load, so after
# a click the script moves the player to the other item in the page itself (Material redraws on that).
my %MATERIAL_ACTION;    # on|off => action

use constant MATERIAL_SCRIPT => 'lmsCommand("$ID",["castnowplaying","toggle"]).then(({data})=>{'
	. 'let r=data&&data.result;if(!r){return;}'
	. 'if(r.message){bus.$emit("showMessage",r.message);}'
	. 'let l=(typeof pluginCustomActions!="undefined"&&pluginCustomActions)?pluginCustomActions.players:undefined;'
	. 'if(l){l.forEach(a=>{if(a.castnp&&a.players){let i=a.players.indexOf("$ID");if(i>=0){a.players.splice(i,1);}'
	. 'if((a.castnp=="on")==(r.on==1)){a.players.push("$ID");}}});}})';

sub postinitPlugin {
	return unless Slim::Utils::PluginManager->isEnabled('Plugins::MaterialSkin::Plugin');
	my $register = Plugins::MaterialSkin::Plugin->can('registerCustomAction') or return;
	for my $state ('on', 'off') {
		$MATERIAL_ACTION{$state} = {
			title   => Slim::Utils::Strings::string($state eq 'on' ? 'PLUGIN_CASTNOWPLAYING_MENU_ON' : 'PLUGIN_CASTNOWPLAYING_MENU_OFF'),
			icon    => $state eq 'on' ? 'cast_connected' : 'cast',
			castnp  => $state,
			players => [],
			script  => MATERIAL_SCRIPT,
		};
	}
	_material_players();
	for my $state ('on', 'off') {
		eval { $register->('players', $MATERIAL_ACTION{$state}); 1 } or $log->warn("Material menu: $@");
	}
}

# a player followed by at least one screen is "on" when any of its screens is on, otherwise "off"
# (lists are changed in place, Material keeps the refs)
sub _material_players {
	return unless %MATERIAL_ACTION;
	my $conf = $prefs->get('devices') || {};
	my (%followed, %on);
	for my $c (values %$conf) {
		next unless $c->{player};
		$followed{ $c->{player} } = 1;
		$on{ $c->{player} } = 1 if $c->{enabled};
	}
	@{ $MATERIAL_ACTION{on}{players} }  = sort grep { $on{$_} } keys %followed;
	@{ $MATERIAL_ACTION{off}{players} } = sort grep { !$on{$_} } keys %followed;
}

sub _cliToggle {
	my $request = shift;
	my $client = $request->client;
	if (!$client) { $request->setStatusBadDispatch; return; }
	my ($on, @names) = toggle($client->id);
	my $msg = !@names ? Slim::Utils::Strings::string('PLUGIN_CASTNOWPLAYING_TOGGLE_NONE')
		: Slim::Utils::Strings::string($on ? 'PLUGIN_CASTNOWPLAYING_TOGGLE_ON' : 'PLUGIN_CASTNOWPLAYING_TOGGLE_OFF') . ': ' . join(', ', @names);
	$request->addResult('on', $on ? 1 : 0);
	$request->addResult('message', $msg);
	$request->setStatusDone;
}

# all screens following $mac go on if none of them is on, otherwise all go off; returns (on, names)
sub _cliVuStat {
	my $request = shift;
	my @l;
	for my $d (sort { $a->name cmp $b->name } values %DEV) {
		my $s = $d->vustat or next;
		push @l, { name => $d->name, age => time - ($s->{at} // 0), map { $_ => $s->{$_} } grep { defined $s->{$_} } qw(lag base max n rv) };
	}
	$request->addResult(screens => \@l);
	$request->setStatusDone;
}

# plugin version (install.xml); the receiver reloads when its own differs
my $RV;
sub version {
	$RV //= eval { Slim::Utils::PluginManager->dataForPlugin(__PACKAGE__)->{version} } // '';
	return $RV;
}

sub toggle {
	my $mac = shift;
	my $conf = $prefs->get('devices') || {};
	my @ids = sort grep { ($conf->{$_}{player} // '') eq $mac } keys %$conf;
	return (0) unless @ids;
	my $on = !grep { $conf->{$_}{enabled} } @ids;
	my %new = map { $_ => { %{ $conf->{$_} } } } keys %$conf;    # copy, so the pref really changes
	$new{$_}{enabled} = $on ? 1 : 0 for @ids;
	$prefs->set('devices', \%new);
	reconfigure();
	return ($on, map { $new{$_}{label} || $new{$_}{name} // $_ } @ids);
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_onEvent);
	Slim::Control::Request::unsubscribe(\&_onWave);
	Plugins::CastNowPlaying::Discovery->stop;
	$_->shutdown for values %DEV;
	%DEV = ();
}

sub getDisplayName { 'PLUGIN_CASTNOWPLAYING' }

# ---------------------------------------------------------------- devices

# (re)build Device objects from prefs; called at start and after settings are saved
sub reconfigure {
	my $conf = $prefs->get('devices') || {};
	for my $id (keys %DEV) {
		next if $conf->{$id} && $conf->{$id}{enabled} && $conf->{$id}{player};
		$DEV{$id}->hide;
		$DEV{$id}->shutdown;
		delete $DEV{$id};
	}
	for my $id (keys %$conf) {
		my $c = $conf->{$id};
		next unless $c->{enabled} && $c->{player};
		$DEV{$id} ||= Plugins::CastNowPlaying::Device->new(id => $id, name => $c->{name});
		if (my $d = Plugins::CastNowPlaying::Discovery->device($id)) {
			$DEV{$id}->set_address($d->{ip}, $d->{port}, $d->{name});
		}
	}
	Plugins::CastNowPlaying::Discovery->refresh;
	_material_players();
	_update($_) for grep { defined } map { Slim::Player::Client::getClient($_) } _followed_players();
}

sub _followed_players {
	my $conf = $prefs->get('devices') || {};
	my %p = map { $conf->{$_}{player} => 1 } grep { $DEV{$_} } keys %$conf;
	return keys %p;
}

sub _devices_for {
	my $mac = shift;
	my $conf = $prefs->get('devices') || {};
	return map { $DEV{$_} } grep { $DEV{$_} && ($conf->{$_}{player} // '') eq $mac } keys %$conf;
}

# mDNS saw a device
sub _seen {
	my ($d, $changed) = @_;
	my $dev = $DEV{ $d->{id} } or return;
	$dev->set_address($d->{ip}, $d->{port}, $d->{name});
	# a TV that just woke up: push the current state so it can launch
	if (my $c = $changed && Slim::Player::Client::getClient(($prefs->get('devices')->{ $d->{id} } || {})->{player} // '')) {
		_update($c);
	}
}

# for the settings page: everything we know about, display devices first
sub known_devices {
	my $conf = $prefs->get('devices') || {};
	my %all;
	for my $d (Plugins::CastNowPlaying::Discovery->devices) {
		$all{ $d->{id} } = { %$d, display => Plugins::CastNowPlaying::MDNS::has_display($d->{ca}), online => 1 };
	}
	for my $id (keys %$conf) {
		$all{$id} ||= { id => $id, name => $conf->{$id}{name} // $id, model => '', display => 1, online => 0 };
	}
	for my $d (values %all) {
		my $c = $conf->{ $d->{id} } || {};    # no autovivification: $conf is the live pref
		$d->{enabled} = $c->{enabled} ? 1 : 0;
		$d->{player} = $c->{player} // '';
		$d->{status} = $DEV{ $d->{id} } ? $DEV{ $d->{id} }->status : '';
		# own name from the settings page; the Cast name stays the fallback
		$d->{castName} = $d->{name};
		$d->{label} = $c->{label} // '';
		$d->{name} = $d->{label} if length $d->{label};
	}
	# stable order: two boxes with the same name must not swap places between page loads
	return [ sort { $b->{display} <=> $a->{display} || lc $a->{name} cmp lc $b->{name}
		|| _ipkey($a->{ip}) cmp _ipkey($b->{ip}) || $a->{id} cmp $b->{id} } values %all ];
}

sub _ipkey {
	my $ip = shift // '';
	return $ip =~ /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/ ? sprintf('%03d%03d%03d%03d', $1, $2, $3, $4) : "~$ip";
}

# ---------------------------------------------------------------- player events

sub _onEvent {
	my $request = shift;
	my $client = $request->client or return;
	my $mac = $client->id;
	return unless _devices_for($mac);
	Slim::Utils::Timers::killTimers($client, \&_update);
	Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + DEBOUNCE, \&_update);
}

sub _onWave {
	my $request = shift;
	# url is a notification parameter (dispatch ['waveform', 'ready', '_url']), not part of the command
	my $url = $request->getParam('_url') // return;
	for my $client (grep { defined } map { Slim::Player::Client::getClient($_) } _followed_players()) {
		my $song = eval { Slim::Player::Playlist::song($client, Slim::Player::Source::playingSongIndex($client)) };
		next unless $song && eval { $song->url } && $song->url eq $url;
		main::INFOLOG && $log->is_info && $log->info('waveform ready: ' . $client->name);
		Slim::Utils::Timers::killTimers($client, \&_update);
		Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + DEBOUNCE, \&_update);
	}
}

sub _update {
	my $client = shift;
	Slim::Utils::Timers::killTimers($client, \&_update);
	Slim::Utils::Timers::killTimers($client, \&_resync);
	my @devs = _devices_for($client->id) or return;

	my ($msg, $mode) = now_playing($client);
	my $power = $client->power;
	my $mac = $client->id;

	if ($mode eq 'play' && $msg->{vu}) {
		Plugins::CastNowPlaying::VU::start($client, sub { _devices_for($mac) });
	}
	else {
		Plugins::CastNowPlaying::VU::stop($client);
	}

	if (!$power || $mode eq 'stop') {
		# stopped: playback restarting later may take the screen again
		$_->release for @devs;
	}
	if (!$power) {
		$_->hide for @devs;
		delete $IDLE_AT{$mac};
		return;
	}

	if ($mode eq 'play') {
		delete $IDLE_AT{$mac};
		$_->show($msg) for @devs;
		Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + RESYNC_EVERY, \&_resync);
		return;
	}

	# paused or stopped: keep the screen while within idleMinutes, then close it
	my $idle = $prefs->get('idleMinutes') // 10;
	$IDLE_AT{$mac} //= time;
	if ($idle > 0 && time - $IDLE_AT{$mac} >= $idle * 60) {
		$_->hide for @devs;
		return;
	}
	# only refresh screens that are already up; a paused player does not launch the receiver
	for my $d (@devs) { $d->show($msg) if $d->status eq 'showing' }
	if ($idle > 0) {
		Slim::Utils::Timers::setTimer($client, $IDLE_AT{$mac} + $idle * 60 + 1, \&_update);
	}
}

sub _resync { _update(shift) }

# ---------------------------------------------------------------- now-playing message

sub now_playing {
	my $client = shift;
	my $req = Slim::Control::Request::executeRequest($client, [ 'status', '-', 1, 'tags:alcdytrITKoNu' ]);
	my $r = $req ? $req->getResults : {};
	my $t = ($r->{playlist_loop} || [])->[0] || {};
	my $base = Slim::Utils::Network::serverURL();

	my @fmt;
	push @fmt, $t->{bitrate} if $t->{bitrate};
	push @fmt, "$t->{samplesize}bit" if $t->{samplesize};
	push @fmt, sprintf('%gkHz', $t->{samplerate} / 1000) if $t->{samplerate};
	push @fmt, $t->{type} if $t->{type};
	my $info = join(', ', @fmt);
	if ($r->{playlist_tracks} && $r->{playlist_tracks} > 1) {
		$info .= ($info ? " \x{2022} " : '') . sprintf('%d of %d', ($r->{playlist_cur_index} // 0) + 1, $r->{playlist_tracks});
	}

	my $cover;
	if (my $a = $t->{artwork_url}) {
		$cover = $a =~ m{^https?://}i ? $a : $base . ($a =~ m{^/} ? '' : '/') . $a;
	}
	elsif (defined $t->{coverid} && $t->{coverid} ne '') {
		$cover = "$base/music/$t->{coverid}/cover_1280x1280.jpg";
	}
	else {
		$cover = "$base/music/current/cover_1280x1280.jpg?player=" . $client->id . '&t=' . int(time);
	}
	# AudioIn's spinning record or cassette is an animated SVG: redrawn every frame (and blurred again as the
	# background) it is too heavy for a Cast device and makes the meters stutter, so the TV gets the still picture.
	$cover =~ s{\.(vinyl|cassette)\.svg\z}{.$1-still.svg} if $cover =~ m{/plugins/AudioIn/art/};

	my $mode = $r->{mode} // 'stop';
	my $msg = {
		type     => (!$t->{title} && $mode eq 'stop') ? 'idle' : 'track',
		title    => $t->{title} // '',
		artist   => $t->{artist} // '',
		album    => $t->{album} // $t->{remote_title} // '',
		year     => $t->{year} || undef,
		trackNum => $t->{tracknum} || undef,
		info     => $info,
		cover    => $cover,
		# AudioIn's live input has no real length; it reports one only while paused (so LMS keeps the stream)
		duration => (($t->{url} // '') =~ /^audioin:/ || ($t->{artwork_url} // '') =~ m{/plugins/AudioIn/}) ? 0 : ($r->{duration} // 0) + 0,
		elapsed  => ($r->{time} // 0) + 0,
		playing  => $mode eq 'play' ? JSON::PP::true() : JSON::PP::false(),
	};
	# the dev copy (0.0.0) does not ask the receiver to reload
	my $rv = version();
	$msg->{rv} = $rv if $rv && $rv ne '0.0.0';
	# audio CD: the receiver shows its CD-player screen when this is present
	if (Plugins::CastNowPlaying::CD::parse_url($t->{url})) {
		my $st = eval {
			my $q = Slim::Control::Request::executeRequest(undef, [ 'audiocd', 'status' ]);
			$q && !$q->isStatusError ? $q->getResults : undef;
		};
		$msg->{cd} = Plugins::CastNowPlaying::CD::info($t->{url}, $st);
		# track waveform (AudioCD 1.6+), once computed; the receiver draws it below the display
		my ($discid, $n) = Plugins::CastNowPlaying::CD::parse_url($t->{url});
		my $wave = eval {
			my $q = Slim::Control::Request::executeRequest(undef, [ 'audiocd', 'wave', "discid:$discid", "track:$n" ]);
			$q && !$q->isStatusError ? Plugins::CastNowPlaying::CD::wave($q->getResults) : undef;
		};
		$msg->{cd}{wave} = $wave if $wave;
		$msg->{cd}{waiting} = $r->{waitingToPlay} ? JSON::PP::true() : JSON::PP::false();
		$msg->{cd}{mode} = $mode;
	}
	# local file, or a stream whose waveform VUMeter recorded: waveform from the Waveform plugin (if it is
	# installed); the receiver draws it instead of the bar. The track's dynamic range (Waveform 0.6+) goes at the end of the line
	# with the format: "... flc • DR12"
	elsif (length($t->{url} // '')) {
		my $res = eval {
			my $q = Slim::Control::Request::executeRequest(undef, [ 'waveform', 'get', "url:$t->{url}" ]);
			$q && !$q->isStatusError ? $q->getResults : undef;
		};
		my $wave = Plugins::CastNowPlaying::CD::wave($res);
		$msg->{wave} = $wave if $wave;
		if (my $dr = Plugins::CastNowPlaying::CD::dr($res)) {
			$msg->{info} = join " \x{2022} ", grep { length } $info, $dr;
		}
	}
	# volume (as in Material): 0-100, muted when "mixer volume" is negative; a fixed volume
	# (digitalVolumeControl 0) is shown as such, the remote does not change it
	if (defined(my $vol = $r->{'mixer volume'})) {
		my $fixed = eval { !(preferences('server')->client($client)->get('digitalVolumeControl') // 1) };
		$msg->{volume} = Plugins::CastNowPlaying::CD::volume($vol, $fixed);
	}
	# VU meter (VUMeter plugin): only for a player running on this server
	if (my $vu = Plugins::CastNowPlaying::VU::info($client->id)) {
		$msg->{vu} = $vu;
	}
	return ($msg, $mode);
}

1;
