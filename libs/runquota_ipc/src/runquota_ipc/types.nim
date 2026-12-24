import std/[net, nativesockets]

# Windows: avoid pulling in std/winlean from this very small types module;
# the public API only needs to expose a discriminated union, and the actual
# Windows handle representation lives in runquota_ipc.nim where we already
# import the necessary headers.

type
  LibraryInfo* = object
    name*: string

  EndpointKind* = enum
    endpointUnsupported
    endpointUnixSocket
    endpointNamedPipe # Windows: native local transport per spec.

  PeerIdentityKind* = enum
    peerIdentityUnavailable
    peerIdentityUser
    peerIdentityProcess

  Endpoint* = object
    kind*: EndpointKind
    path*: string
    rendezvousPath*: string
      ## The FILESYSTEM path a named-pipe endpoint was derived from, or ""
      ## when it was named as a pipe outright. A Unix socket IS a filesystem
      ## path, so there it is simply ``path``; a Windows pipe lives in the
      ## kernel object namespace, and without this the directory the caller
      ## named -- where the published stats table lives beside it -- would be
      ## lost the moment the name was mapped onto a pipe.

  PeerIdentity* = object
    kind*: PeerIdentityKind
    processId*: uint64
    userId*: uint64
      ## The peer's OWNER ID (`runquota_core/owner_id`): the uid on POSIX,
      ## the hash of `sid` on Windows. Meaningful only when `kind` is not
      ## `peerIdentityUnavailable`; read it through `ownerIdOf`, which
      ## answers none rather than 0 when there is no credential.
    groupId*: uint64
    # Windows: the textual SID of the peer when available (empty otherwise).
    sid*: string
    elevatedAdministrator*: bool
      ## Windows: the peer's token had ``BUILTIN\Administrators`` enabled
      ## when the connection was accepted, read from the SAME token as
      ## ``sid``. Decided once, at accept, so a pid reused later cannot
      ## lend a connection somebody else's elevation. Always false on POSIX.

  AcceptedConnection* = object
    case kind*: EndpointKind
    of endpointUnixSocket:
      handle*: SocketHandle
    of endpointNamedPipe:
      # Windows: the just-connected named-pipe instance, stored as an int so
      # this header does not need to depend on Windows-specific aliases.
      pipeHandle*: int
    else:
      discard

  AttestedConnection* = object
    ## How a client connection reached its endpoint when the endpoint's owner
    ## or group could not be named from this process's user namespace and an
    ## attestation made outside the namespace was relied on instead
    ## (`runquota_ipc/endpoint_attestation`). `used` is false for every
    ## ordinary connection.
    used*: bool
    socketPath*: string
    device*: uint64
    inode*: uint64
    descriptor*: int
      ## The inherited socket descriptor the connect went through, or -1
      ## when the client opened the attested path itself.

  LocalConnection* = object
    endpoint*: Endpoint
    attested*: AttestedConnection
    collecting*: bool
      ## Answers are being kept in `collected` rather than written: their
      ## handler runs under a lock no write may wait under.
    collected*: seq[string]
      ## The frames kept, in the order they were given, for the holder of
      ## the connection to write once the lock is released.
    case kind*: EndpointKind
    of endpointUnixSocket:
      socket*: Socket
    of endpointNamedPipe:
      # Windows: the active named-pipe handle for this connection.
      pipeHandle*: int
    else:
      discard

  LocalListener* = object
    endpoint*: Endpoint
    case kind*: EndpointKind
    of endpointUnixSocket:
      socket*: Socket
      boundDevice*: uint64
      boundInode*: uint64
        ## The socket inode this listener created, taken right after `bind`.
        ## `close` unlinks the path only while it still names THAT inode, so
        ## a listener never removes a socket another daemon has since bound
        ## at the same path. Zero when it could not be read.
    of endpointNamedPipe:
      # Windows: name we listen on; each accept creates a fresh pipe instance.
      # The currently pre-created (but not yet ConnectClient-returned) instance
      # is parked here so accept can ConnectNamedPipe on it before pre-creating
      # the next one.
      pendingPipeHandle*: int
    else:
      discard
