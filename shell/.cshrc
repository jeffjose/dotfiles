# Environment & PATH: set for every shell, including non-interactive ones
# (ssh host cmd, VS Code Remote extension host / tasks). Must stay silent.

# tcsh runs postcmd before every line of a sourced file. On a re-source
# (`source ~/.cshrc`) the hooks from the first load — twig's history append,
# screen-title's date + scrn-title forks — would fire for each of the ~900
# lines here and in .aliases, about 4s. twig and screen-title set it again at
# the end.
unalias postcmd

    # EDITOR
    setenv EDITOR nvim

    # P4 Diff
    setenv P4DIFF meld

    setenv GRADLEPATH           /opt/gradle
    setenv GOPATH               $HOME/go
    setenv BUNPATH               $HOME/.bun/
    setenv DARTPATH             /usr/lib/dart
    setenv GOOGLEDARTPATH       /usr/lib/google-dartlang
    setenv CARGOPATH            $HOME/.cargo
    setenv PYENVPATH            $HOME/.pyenv
    setenv MISEPATH             $HOME/.local/share/mise/shims

    # mise's npm: backend shells out to npm install. These force scripts to run
    # and stop omit=optional from skipping platform-native deps — required for
    # @anthropic-ai/claude-code, sass, and similar packages to install cleanly.
    setenv npm_config_ignore_scripts false
    setenv npm_config_omit ''

    setenv PNPM_HOME            $HOME/.pnpm
    setenv ANDROID_HOME         $HOME/Android/Sdk
    setenv ANDROID_NDK_HOME     $HOME/Android/Ndk
    setenv ANDROID_SDK_ROOT     $HOME/Android/Sdk
    setenv ANDROID_VER          30.0.2

    setenv BREWPATH /home/linuxbrew/.linuxbrew
    setenv LMSTUDIOPATH $HOME/.lmstudio

    # Build PATH with only existing directories
    if ( ! $?__MY_PATHS_ARE_SET ) then
        set new_path = ""

        # Add each directory only if it exists
        if (-d ${GRADLEPATH}/bin) set new_path = "${new_path}:${GRADLEPATH}/bin"
        # cargo before the mise shims, so a `cargo install --path .` of a tool
        # under development wins over the copy mise built from its main branch.
        if (-d ${CARGOPATH}/bin) set new_path = "${new_path}:${CARGOPATH}/bin"
        if (-d ${MISEPATH}) set new_path = "${new_path}:${MISEPATH}"
        if (-d ${PYENVPATH}/bin) set new_path = "${new_path}:${PYENVPATH}/bin"
        if (-d ${BREWPATH}/bin) set new_path = "${new_path}:${BREWPATH}/bin"
        if (-d ${GOPATH}/bin) set new_path = "${new_path}:${GOPATH}/bin"
        if (-d ${PNPM_HOME}) set new_path = "${new_path}:${PNPM_HOME}"
        if (-d ${BUNPATH}/bin) set new_path = "${new_path}:${BUNPATH}/bin"
        if (-d ${DARTPATH}/bin) set new_path = "${new_path}:${DARTPATH}/bin"
        if (-d ${GOOGLEDARTPATH}/bin) set new_path = "${new_path}:${GOOGLEDARTPATH}/bin"
        if (-d ${ANDROID_HOME}/emulator) set new_path = "${new_path}:${ANDROID_HOME}/emulator"
        if (-d ${ANDROID_HOME}/tools/bin) set new_path = "${new_path}:${ANDROID_HOME}/tools/bin"
        if (-d ${ANDROID_HOME}/platform-tools) set new_path = "${new_path}:${ANDROID_HOME}/platform-tools"
        if (-d ${ANDROID_HOME}/build-tools/${ANDROID_VER}) set new_path = "${new_path}:${ANDROID_HOME}/build-tools/${ANDROID_VER}"
        if (-d ${HOME}/.pub-cache/bin) set new_path = "${new_path}:${HOME}/.pub-cache/bin"
        if (-d ${HOME}/bin) set new_path = "${new_path}:${HOME}/bin"
        if (-d ${HOME}/.local/bin) set new_path = "${new_path}:${HOME}/.local/bin"
        if (-d ${HOME}/.local/share/multi-cli/bin) set new_path = "${new_path}:${HOME}/.local/share/multi-cli/bin"  # multi-cli
        if (-d ${LMSTUDIOPATH}/bin) set new_path = "${new_path}:${LMSTUDIOPATH}/bin"
        if (-d /usr/sbin) set new_path = "${new_path}:/usr/sbin"

        # Remove leading colon and append to existing PATH
        setenv PATH `echo $new_path | sed 's/^://'`:${PATH}

        unset new_path
        setenv __MY_PATHS_ARE_SET 1
    endif

    # Keep ~/.cargo/bin ahead of the mise shims in shells that inherited a PATH.
    #
    # The guard above is an environment variable, so a shell started from a
    # long-lived parent (VS Code, tmux, the desktop session) inherits it along
    # with whatever PATH that parent built, possibly from an older version of
    # this file with the two the other way round — and nothing short of logging
    # out would fix the order. Move cargo to the front when it sits behind the
    # shims; once it does not, this matches nothing and costs nothing.
    if ("${PATH}" =~ *"${MISEPATH}:"*"${CARGOPATH}/bin"*) then
        setenv PATH ${CARGOPATH}/bin:`echo "${PATH}" | tr ':' '\n' | \grep -vxF "${CARGOPATH}/bin" | paste -sd: -`
    endif

    # Drop AppImage mountpoints inherited from a parent process.
    #
    # An AppImage's AppRun exports PATH="$APPDIR/usr/bin:..." before it execs
    # the app, and VS Code's integrated terminals inherit that environment. The
    # guard above is already set by then, so those entries stay ahead of ~/bin —
    # and $APPDIR/usr/bin holds the GUI Electron binary *named* `code`, which
    # ignores every CLI flag and just opens a window. They also go stale on
    # every restart, since the mountpoint is random per launch.
    if ("${PATH}" =~ *"/tmp/.mount_"*) then
        setenv PATH `echo "${PATH}" | tr ':' '\n' | \grep -v '^/tmp/\.mount_' | paste -sd: -`
    endif

    #setenv PYTHONPATH $HOME/.local/lib/python2.7/site-packages:/usr/local/buildtools/current/sitecustomize

    setenv PIPENV_PYTHON $HOME/.pyenv/shims/python

    # Use public PyPI to bypass corporate Airlock registry (/etc/pip.conf, /etc/uv/uv.toml)
    setenv PIP_INDEX_URL https://pypi.org/simple/
    setenv UV_INDEX_URL https://pypi.org/simple/

    setenv LD_LIBRARY_PATH /lib:/usr/lib:/usr/local/lib

# Everything below is for interactive shells only
if ( ! $?prompt ) exit

   # Fixes vertical scrolling issues in vim
   if ( "$TERM" !~ "screen*" ) then
     setenv TERM xterm-256color
   endif

# Auto correct turn'd on
# Possible values = (cmd complete all)
    set correct = all

# Tab completions in color
    set autolist
    set color
    set colorcat

# Distinguish between files and folders in TAB completion
    set addsuffix
    set rmstar

# Enabled "complete" to "enhance"
# If you have a file called "complete.tcs" and you
# want to edit it, do "vi c.t<TAB>" and that's it
    set complete = enhance

# Keybindings
    bindkey " "  magic-space
    bindkey "" complete-word-fwd

    bindkey -k up   history-search-backward
    bindkey -k down history-search-forward

    bindkey -s "^x" "exit^M"

    set ignoreeof  # prevent accidental shell termination

# History
    set history = 10000
    set savehist = (10000 merge)
    set histfile = ~/.history

# Colors
#setenv LS_COLORS "rs=0:di=01;34:ln=01;36:mh=00:pi=40;33:so=01;35:do=01;35:bd=40;33;01:cd=40;33;01:or=40;31;01:mi=01;05;37;41:su=37;41:sg=30;43:ca=30;41:tw=30;42:ow=34;42:st=37;44:ex=01;00:*.tar=01;31:*.tgz=01;31:*.arj=01;31:*.taz=01;31:*.lzh=01;31:*.lzma=01;31:*.tlz=01;31:*.txz=01;31:*.zip=01;31:*.z=01;31:*.Z=01;31:*.dz=01;31:*.gz=01;31:*.lz=01;31:*.xz=01;31:*.bz2=01;31:*.tbz=01;31:*.tbz2=01;31:*.bz=01;31:*.tz=01;31:*.deb=01;31:*.rpm=01;31:*.jar=01;31:*.war=01;31:*.ear=01;31:*.sar=01;31:*.rar=01;31:*.ace=01;31:*.zoo=01;31:*.cpio=01;31:*.7z=01;31:*.rz=01;31:*.jpg=01;35:*.jpeg=01;35:*.gif=01;35:*.bmp=01;35:*.pbm=01;35:*.pgm=01;35:*.ppm=01;35:*.tga=01;35:*.xbm=01;35:*.xpm=01;35:*.tif=01;35:*.tiff=01;35:*.png=01;35:*.svg=01;35:*.svgz=01;35:*.mng=01;35:*.pcx=01;35:*.mov=01;35:*.mpg=01;35:*.mpeg=01;35:*.m2v=01;35:*.mkv=01;35:*.ogm=01;35:*.mp4=01;35:*.m4v=01;35:*.mp4v=01;35:*.vob=01;35:*.qt=01;35:*.nuv=01;35:*.wmv=01;35:*.asf=01;35:*.rm=01;35:*.rmvb=01;35:*.flc=01;35:*.avi=01;35:*.fli=01;35:*.flv=01;35:*.gl=01;35:*.dl=01;35:*.xcf=01;35:*.xwd=01;35:*.yuv=01;35:*.cgm=01;35:*.emf=01;35:*.axv=01;35:*.anx=01;35:*.ogv=01;35:*.ogx=01;35:*.aac=01;36:*.au=01;36:*.flac=01;36:*.mid=01;36:*.midi=01;36:*.mka=01;36:*.mp3=01;36:*.mpc=01;36:*.ogg=01;36:*.ra=01;36:*.wav=01;36:*.axa=01;36:*.oga=01;36:*.spx=01;36:*.xspf=01;36:*.pdf=00;33:*.ps=00;33:*.ps.gz=00;33:*.txt=00;33:*.patch=00;33:*.diff=00;33:*.log=00;33:*.tex=00;33:*.xls=00;33:*.xlsx=00;33:*.ppt=00;33:*.pptx=00;33:*.rtf=00;33:*.doc=00;33:*.docx=00;33:*.odt=00;33:*.ods=00;33:*.odp=00;33:*.xml=00;33:*.epub=00;33:*.abw=00;33:*.htm=00;33:*.html=00;33:*.shtml=00;33:*.wpd=00;33:"
    setenv LS_COLORS 'no=00:fi=00:di=01;97:ow=01;97:st=01;97:tw=01;97:ln=01;36:pi=40;33:so=01;35:bd=40;33;01:cd=40;33;01:or=01;05;37;41:mi=00;00;00;41:ex=01;32:*.cmd=01;32:*.exe=01;32:*.com=01;32:*.btm=01;32:*.bat=01;32:*.sh=01;32:*.csh=01;32:*.tar=01;31:*.tgz=01;31:*.arj=01;31:*.taz=01;31:*.lzh=01;31:*.zip=01;31:*.z=01;31:*.Z=01;31:*.gz=01;31:*.bz2=01;31:*.bz=01;31:*.tz=01;31:*.rpm=01;31:*.cpio=01;31:*.jpg=01;35:*.jpeg=01;35:*.gif=01;35:*.bmp=01;35:*.xbm=01;35:*.xpm=01;35:*.png=01;35:*.tif=01;35:*.r=01;35:*.map=01;35:*.adb=01;98:*.pdf=01;35'

    source ~/.aliases

    # cd completions should ignore blaze directories
    complete cd 'p/1/d:^{blaze-bin,blaze-genfiles,blaze-google3,blaze-out,blaze-testlogs,READONLY}/'

    complete sudo 'p/1/c/'
    complete kill 'p/*/`ps -eo pid`/'

# After a 'Ctrl-Z', list all the jobs
    set listjobs

    # Set Caps Lock to Ctrl
    #
    # if Caps Lock gets stuck in "on" position, run `setxkbmap -option` to undo the following line
    #setxkbmap -option caps:ctrl_modifier
    #~/.xsession


# Synaptics
# This has to be done because my touchpad kinda broke after update to 15.10
#    # Speed up 2 finger scroll speed
#    synclient VertScrollDelta=50
#    synclient HorizScrollDelta=50
#
#    # 1 finger = Click
#    synclient TapButton1=1
#    # 2 finger = Right Click Menu
#    synclient TapButton2=3
#    # 3 finger = Middle
#    synclient TapButton3=2


# Various usage statistics set with the time command.
# Do "man tcsh" to find about more data that can be shown here.
# Only shows for commands taking > 8 seconds
    set time=(8 "\
─────────────────────────────────────────\
  Elapsed time       : %Es\
  CPU usage          : %P\
  User / System time : %Us / %Ss\
  Memory (max RSS)   : %Mk\
  I/O operations     : %I+%O (in+out)\
─────────────────────────────────────────\
    ")

    # A terminal started by a program launched from inside screen (`code .`
    # in a screen window) inherits STY and screen's TERMCAP but isn't in
    # screen; TERM tells. Drop them, or the screen-title hooks write screen's
    # title escapes into, say, VS Code's terminal.
    if ($?STY) then
        if ("$TERM" !~ screen*) unsetenv STY WINDOW TERMCAP
    endif
    # VS Code's terminal and jot (~/scripts/jot) have splits and
    # workspaces of their own: screen is not started in either.
    set _vscode = 0
    if ($?TERM_PROGRAM) then
        if ("$TERM_PROGRAM" == vscode || "$TERM_PROGRAM" == jot) set _vscode = 1
    endif

    # Keep ~/.ssh/auth_sock pointed at a live agent; inside screen/tmux use the
    # symlink so reattached windows follow new SSH sessions.
    if ( -x ~/.ssh/ensure-auth-sock ) then
        ~/.ssh/ensure-auth-sock
        if ( $status == 0 && ( $?STY || $?TMUX ) ) then
            setenv SSH_AUTH_SOCK ~/.ssh/auth_sock
        endif
    endif

    if ($?STY) then
        # Inside a screen session. Do nothing
    else if ($?SSH_CLIENT) then
        # Inside an ssh session. Do nothing
    else if ($?REMOTEHOST) then
        # Inside VS Code Remote Tunnel. Do nothing
    else if ($?VSCODE_IPC_HOOK_CLI || $_vscode) then
        # Inside VS Code terminal (local). Do nothing
    else
        # A blank terminal session.
        # Get or create the session named 'default'. scrn-attach also lets
        # `scrnx host` swap it for host's session in this same terminal.
        ~/dotfiles/bin/scrn-attach default
    endif

#eval `starship init tcsh`

# The prompt, history and z come from twig (~/scripts/twig) where it is
# installed; elsewhere, the shell-script prompt.
if ( -X twig && ! $?TWIG_OFF ) then
    eval "`twig init tcsh`"
    alias recent 'twig dirs'
else
    source ~/.prompt

    # Setup our precmd; this gets executed before every prompt
    alias precmd 'source ~/.precmd'

    # cwdcmd gets executed after every cd
    alias cwdcmd 'source ~/.cwdcmd'
endif

# In jot, mark prompts, commands and their output for it (OSC 133). It
# adds to the precmd and postcmd set above.
if ($?TERM_PROGRAM) then
    if ("$TERM_PROGRAM" == jot && -r ~/dotfiles/shell/jot.tcsh) source ~/dotfiles/shell/jot.tcsh
endif

# Inside screen, name each window after its folder and what it is running, for
# the status line. It adds to the precmd and postcmd set above, so it goes last.
# Over ssh from inside screen (TERM is screen's) the remote shell does the same,
# with its host in front: "@basalt:logs".
set _scrn_remote = 0
if ( $?SSH_CONNECTION ) then
    if ( "$TERM" =~ screen* ) set _scrn_remote = 1
endif
if ( ( $?STY || $_scrn_remote ) && -r ~/dotfiles/shell/screen-title.tcsh ) then
    source ~/dotfiles/shell/screen-title.tcsh
endif

# Back from a reboot, a jot pane takes up the Claude Code session that ran in
# it (by JOT_PANE_KEY), and a VS Code terminal one from no jot pane in its folder
# (dotfiles/bin/claude-sessions; twig's notice says when
# some are waiting). Python starts only while some are, or once after a boot.
# A pane jot resumed itself (Restore, see jot's resume.rs) says JOT_RESUMED:
# its session is not claimed again when it ends.
if ( $?_vscode ) then
    if ( $_vscode && -X claude-sessions && ! $?JOT_RESUMED ) then
        if ( -e ~/.local/state/claude-sessions/pending.json || ! -e /run/user/$uid/claude-sessions-boot ) then
            set _claude_resume = "`claude-sessions claim`"
            if ( "$_claude_resume" != "" ) eval "$_claude_resume"
            unset _claude_resume
        endif
    endif
endif
