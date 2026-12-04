{
  security.rtkit.enable = true;

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # No JACK: nothing installed is a JACK client. `jack.enable` is deprecated from 26.11 (it
    # puts PipeWire's libjack on a session-wide LD_LIBRARY_PATH); a JACK app would instead get
    # pkgs.pipewire.jack and run under its `pw-jack` wrapper.
  };
}
