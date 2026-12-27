(*
 * Copyright (c) Facebook, Inc. and its affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 *)

open! IStd
open PulseBasicInterface
open PulseDomainInterface
open PulseOperationResult.Import
open PulseModelsImport
module DSL = PulseModelsDSL
module Cplusplus = PulseModelsCpp
module GenericArrayBackedCollection = PulseModelsGenericArrayBackedCollection
module StringSet = Stdlib.Set.Make (String)

let mk_java_field pkg clazz field =
  Fieldname.make (Typ.JavaClass (JavaClassName.make ~package:(Some pkg) ~classname:clazz)) field


let load_field path field location obj astate =
  let* astate, field_addr =
    PulseOperations.eval_access path Read location obj (FieldAccess field) astate
  in
  let+ astate, field_val =
    PulseOperations.eval_access path Read location field_addr Dereference astate
  in
  (astate, field_addr, field_val)


let write_field path field new_val location addr astate =
  let* astate, field_addr =
    PulseOperations.eval_access path Write location addr (FieldAccess field) astate
  in
  PulseOperations.write_deref path location ~ref:field_addr ~obj:new_val astate


let instance_of (argv, hist) typeexpr : model_no_non_disj =
 fun {location; path; ret= ret_id, _} astate ->
  if Language.curr_language_is Hack then (
    let event = Hist.call_event path location "Hack.instanceof" in
    let res_addr = AbstractValue.mk_fresh () in
    match typeexpr with
    | Exp.Sizeof {typ; nullable} ->
        Logging.d_printfln "hack instanceof typ=%a, nullable=%b" (Typ.pp Pp.text) typ nullable ;
        let<++> astate = PulseArithmetic.and_equal_instanceof res_addr argv typ ~nullable astate in
        PulseOperations.write_id ret_id (res_addr, Hist.add_event event hist) astate
    | _ ->
        Logging.d_printfln "typeexpr didn't match!" ;
        astate |> Basic.ok_continue )
  else
    let event = Hist.call_event path location "Java.instanceof" in
    let res_addr = AbstractValue.mk_fresh () in
    match typeexpr with
    | Exp.Sizeof {typ; nullable} ->
        let<++> astate = PulseArithmetic.and_equal_instanceof res_addr argv typ ~nullable astate in
        PulseOperations.write_id ret_id (res_addr, Hist.add_event event hist) astate
    (* The type expr is sometimes a Var expr but this is not expected.
       This seems to be introduced by inline mechanism of Java synthetic methods during preanalysis *)
    | _ ->
        astate |> Basic.ok_continue


let call_may_throw_exception (exn : JavaClassName.t) : model_no_non_disj =
 fun {location; path; analysis_data} astate ->
  let ret_addr = AbstractValue.mk_fresh () in
  let exn_name = JavaClassName.to_string exn in
  let desc = Printf.sprintf "throw_%s" exn_name in
  let ret_alloc_hist = Hist.single_alloc path location desc in
  let typ = Typ.mk_struct (Typ.JavaClass exn) in
  let astate = PulseArithmetic.and_dynamic_type_is_unsafe ret_addr typ location astate in
  let ret_var = Procdesc.get_ret_var analysis_data.proc_desc in
  let astate, ref = PulseOperations.eval_var path location ret_var astate in
  let obj = (ret_addr, ret_alloc_hist) in
  let<*> astate = PulseOperations.write_deref path location ~ref ~obj astate in
  [Ok (ExceptionRaised astate)]


let throw : model_no_non_disj = fun _ astate -> [Ok (ExceptionRaised astate)]
(* Note that the Java frontend should have inserted an assignment of the
   thrown object to the `ret` variable just before this instruction. *)

module Object = struct
  (* naively modeled as shallow copy. *)
  let clone src_pointer_hist : model_no_non_disj =
   fun {path; location; ret= ret_id, _} astate ->
    let event = Hist.call_event path location "Object.clone" in
    let<*> astate, obj =
      PulseOperations.eval_access path Read location src_pointer_hist Dereference astate
    in
    let<+> astate, obj_copy = PulseOperations.shallow_copy path location obj astate in
    PulseOperations.write_id ret_id (fst obj_copy, Hist.add_event event (snd obj_copy)) astate
end

module Iterator = struct
  let constructor ~desc init : model_no_non_disj =
   fun {path; location; ret} astate ->
    let event = Hist.call_event path location desc in
    let ref = (AbstractValue.mk_fresh (), Hist.single_event event) in
    let<+> astate =
      GenericArrayBackedCollection.Iterator.construct path location event ~init ~ref astate
    in
    PulseOperations.write_id (fst ret) ref astate


  (* {curr -> v_c} is modified to {curr -> v_fresh} and returns array[v_c] *)
  let next ~desc iter : model_no_non_disj =
   fun {path; location; ret} astate ->
    let event = Hist.call_event path location desc in
    let new_index = AbstractValue.mk_fresh () in
    let<*> astate, (curr_index, curr_index_hist) =
      GenericArrayBackedCollection.Iterator.to_internal_pointer path Read location iter astate
    in
    let<*> astate, (curr_elem_val, curr_elem_hist) =
      GenericArrayBackedCollection.element path location iter curr_index astate
    in
    let<+> astate =
      PulseOperations.write_field path location ~ref:iter
        GenericArrayBackedCollection.Iterator.internal_pointer
        ~obj:(new_index, Hist.add_event event curr_index_hist)
        astate
    in
    PulseOperations.write_id (fst ret) (curr_elem_val, Hist.add_event event curr_elem_hist) astate


  (* {curr -> v_c } is modified to {curr -> v_fresh} and writes to array[v_c] *)
  let remove ~desc iter : model_no_non_disj =
   fun {path; location} astate ->
    let event = Hist.call_event path location desc in
    let new_index = AbstractValue.mk_fresh () in
    let<*> astate, (curr_index, curr_index_hist) =
      GenericArrayBackedCollection.Iterator.to_internal_pointer path Read location iter astate
    in
    let<*> astate =
      PulseOperations.write_field path location ~ref:iter
        GenericArrayBackedCollection.Iterator.internal_pointer
        ~obj:(new_index, Hist.add_event event curr_index_hist)
        astate
    in
    let new_elem = AbstractValue.mk_fresh () in
    let<*> astate, arr = GenericArrayBackedCollection.eval path Read location iter astate in
    let<+> astate =
      PulseOperations.write_arr_index path location ~ref:arr ~index:curr_index
        ~obj:(new_elem, Hist.add_event event curr_index_hist)
        astate
    in
    astate
end

module Resource = struct
  let allocate_aux ~exn_class_name ((this, _) as this_obj) delegation_opt : model_no_non_disj =
   fun ({location; callee_procname; path; analysis_data= {tenv}} as model_data) astate ->
    let[@warning "-partial-match"] (Some (Typ.JavaClass class_name)) =
      Procname.get_class_type_name callee_procname
    in
    let allocator = Attribute.JavaResource class_name in
    let astate, this_obj =
      PulseTaintOperations.taint_allocation tenv path location
        ~typ_desc:(Typ.Tstruct (Typ.JavaClass class_name)) ~alloc_desc:"Java resource"
        ~allocator:(Some allocator) this_obj astate
    in
    let post = PulseOperations.allocate allocator location this astate in
    let delegated_state =
      let<+> post =
        Option.value_map delegation_opt ~default:(Ok post) ~f:(fun obj ->
            write_field path PulseOperations.ModeledField.delegated_release obj location this_obj
              post )
      in
      post
    in
    let exn_state =
      Option.value_map exn_class_name ~default:[] ~f:(fun cn ->
          call_may_throw_exception (JavaClassName.from_string cn) model_data astate )
    in
    delegated_state @ exn_state


  let allocate ?exn_class_name this_arg : model_no_non_disj =
    allocate_aux ~exn_class_name this_arg None


  let allocate_with_delegation ?exn_class_name () this_arg delegation : model_no_non_disj =
    allocate_aux ~exn_class_name this_arg (Some delegation)


  (* Like [allocate_returned] below, for static factories such as [URLClassLoader.newInstance] that
     do not declare a checked exception. *)
  let allocate_returned_no_exception class_name : model_no_non_disj =
   fun ({callee_procname} as model_data) astate ->
    let allocator = Attribute.JavaResource (JavaClassName.from_string class_name) in
    let desc = Procname.to_simplified_string ~withclass:true callee_procname in
    let<++> astate = Basic.alloc_not_null ~desc allocator None ~initialize:true model_data astate in
    astate


  (* Static factories such as [java.nio.file.Files.newInputStream] return a fresh resource
     without going through a modeled constructor, so the returned object was never tracked
     (#2110). Allocate the return value as a resource of type [class_name] directly. *)
  let allocate_returned ~exn_class_name class_name : model_no_non_disj =
   fun model_data astate ->
    allocate_returned_no_exception class_name model_data astate
    @ call_may_throw_exception (JavaClassName.from_string exn_class_name) model_data astate


  (* [FileInputStream.getChannel] and friends return a channel that is closed together with the
     stream, and closing the channel closes the stream. The channel is not a separate resource, but
     closing it must release the stream, otherwise the stream looks leaked or, when the call is left
     unknown, is not tracked at all (#2103). *)
  let get_channel stream : model_no_non_disj =
   fun {path; location; ret= ret_id, _} astate ->
    let event = Hist.call_event path location "getChannel" in
    let channel = (AbstractValue.mk_fresh (), Hist.single_event event) in
    let<+> astate =
      write_field path PulseOperations.ModeledField.delegated_release stream location channel astate
    in
    PulseOperations.write_id ret_id channel astate


  (* [Socket.getInputStream] and [Socket.getOutputStream] share the socket's lifetime: closing the
     stream closes the socket, and closing the socket closes the stream. Allocate the returned
     stream as a resource and point [delegated_release] both ways, so either [close] releases both.
     The stream stays reachable while the socket does, so the leak is reported when the socket
     becomes unreachable. *)
  let socket_stream ~stream_class_name socket : model_no_non_disj =
   fun ({callee_procname; path; location; ret= ret_id, _} as model_data) astate ->
    let allocator = Attribute.JavaResource (JavaClassName.from_string stream_class_name) in
    let desc = Procname.to_simplified_string ~withclass:true callee_procname in
    let alloc_state =
      let<**> astate =
        Basic.alloc_not_null ~desc allocator None ~initialize:true model_data astate
      in
      match PulseOperations.read_id ret_id astate with
      | None ->
          Basic.ok_continue astate
      | Some stream ->
          let<*> astate =
            write_field path PulseOperations.ModeledField.delegated_release socket location stream
              astate
          in
          let<+> astate =
            write_field path PulseOperations.ModeledField.delegated_release stream location socket
              astate
          in
          astate
    in
    alloc_state


  (* Common java.sql.Connection calls that do not close the connection. Left unknown, any of them
     makes Pulse stop tracking the connection (#2111). *)
  let jdbc_connection_usage_modeled =
    StringSet.of_list
      [ "commit"
      ; "createStatement"
      ; "getAutoCommit"
      ; "getMetaData"
      ; "isClosed"
      ; "isValid"
      ; "prepareCall"
      ; "prepareStatement"
      ; "rollback"
      ; "setAutoCommit"
      ; "setReadOnly"
      ; "setTransactionIsolation" ]


  (* [java.io.RandomAccessFile] reads, writes and seeks. None of them closes the file, and all of
     them may throw [IOException]. Left unknown, any of them makes Pulse stop tracking the file, so
     a file that is not closed when one of these calls throws, or that is never closed, is not
     reported. *)
  let random_access_file_usage_modeled_throws_IOException =
    StringSet.of_list
      [ "getFD"
      ; "getFilePointer"
      ; "length"
      ; "read"
      ; "readBoolean"
      ; "readByte"
      ; "readChar"
      ; "readDouble"
      ; "readFloat"
      ; "readFully"
      ; "readInt"
      ; "readLine"
      ; "readLong"
      ; "readShort"
      ; "readUTF"
      ; "readUnsignedByte"
      ; "readUnsignedShort"
      ; "seek"
      ; "setLength"
      ; "skipBytes"
      ; "write"
      ; "writeBoolean"
      ; "writeByte"
      ; "writeBytes"
      ; "writeChar"
      ; "writeChars"
      ; "writeDouble"
      ; "writeFloat"
      ; "writeInt"
      ; "writeLong"
      ; "writeShort"
      ; "writeUTF" ]


  let inputstream_resource_usage_modeled_throws_IOException =
    StringSet.of_list ["available"; "read"; "reset"; "skip"]


  let inputstream_resource_usage_modeled_do_not_throws = StringSet.of_list ["mark"; "markSupported"]

  (* [java.io.ObjectInputStream] and [java.io.ObjectOutputStream] read/write methods do not close
     the stream and may throw [IOException]. Left unknown, any of them makes Pulse drop the stream,
     so forgetting [close] or leaking when a read/write throws is missed.
     [getObjectInputFilter] and [setObjectInputFilter] do not throw checked exceptions. *)
  let object_input_stream_usage_modeled_throws_IOException =
    StringSet.of_list
      [ "defaultReadObject"
      ; "readBoolean"
      ; "readByte"
      ; "readChar"
      ; "readDouble"
      ; "readFields"
      ; "readFloat"
      ; "readFully"
      ; "readInt"
      ; "readLine"
      ; "readLong"
      ; "readObject"
      ; "readShort"
      ; "readUTF"
      ; "readUnshared"
      ; "readUnsignedByte"
      ; "readUnsignedShort"
      ; "registerValidation"
      ; "skipBytes" ]


  let object_input_stream_usage_modeled =
    StringSet.of_list ["getObjectInputFilter"; "setObjectInputFilter"]


  let object_output_stream_usage_modeled_throws_IOException =
    StringSet.of_list
      [ "defaultWriteObject"
      ; "putFields"
      ; "reset"
      ; "useProtocolVersion"
      ; "writeBoolean"
      ; "writeByte"
      ; "writeBytes"
      ; "writeChar"
      ; "writeChars"
      ; "writeDouble"
      ; "writeFields"
      ; "writeFloat"
      ; "writeInt"
      ; "writeLong"
      ; "writeObject"
      ; "writeShort"
      ; "writeUTF"
      ; "writeUnshared" ]


  let reader_resource_usage_modeled_throws_IOException =
    StringSet.of_list ["read"; "ready"; "reset"; "skip"]


  let reader_resource_usage_modeled_do_not_throws = StringSet.of_list ["mark"; "markSupported"]

  (* [BufferedReader.readLine] returns null at end of input and may throw [IOException]. Left
     unknown, Pulse does not invalidate that null, so dereferencing the result is missed (#2109),
     and the reader stops being tracked. *)
  let read_line : model_no_non_disj =
   fun ({path; location; ret= ret_id, _} as model_data) astate ->
    let event = Hist.call_event path location "java.io.BufferedReader.readLine" in
    let hist = Hist.single_event event in
    let null_val = AbstractValue.mk_fresh () in
    let line_val = AbstractValue.mk_fresh () in
    let null_state =
      let<++> astate = PulseArithmetic.and_eq_int null_val IntLit.zero astate in
      let astate = PulseOperations.write_id ret_id (null_val, hist) astate in
      PulseOperations.invalidate path
        (StackAddress (Var.of_id ret_id, hist))
        location (ConstantDereference IntLit.zero) (null_val, hist) astate
    in
    let line_state =
      let<++> astate = PulseArithmetic.and_positive line_val astate in
      PulseOperations.write_id ret_id (line_val, hist) astate
    in
    let exn_state =
      call_may_throw_exception (JavaClassName.from_string "java.io.IOException") model_data astate
    in
    null_state @ line_state @ exn_state


  (* [ZipInputStream.getNextEntry] and [JarInputStream.getNextJarEntry] return null when there are
     no more entries and may throw [IOException]. Left unknown, Pulse misses that null dereference
     and drops the stream, so a stream that is not closed after the call is not reported. *)
  let zip_next_entry : model_no_non_disj =
   fun ({callee_procname; path; location; ret= ret_id, _} as model_data) astate ->
    let desc = Procname.to_simplified_string ~withclass:true callee_procname in
    let event = Hist.call_event path location desc in
    let hist = Hist.single_event event in
    let null_val = AbstractValue.mk_fresh () in
    let entry_val = AbstractValue.mk_fresh () in
    let null_state =
      let<++> astate = PulseArithmetic.and_eq_int null_val IntLit.zero astate in
      let astate = PulseOperations.write_id ret_id (null_val, hist) astate in
      PulseOperations.invalidate path
        (StackAddress (Var.of_id ret_id, hist))
        location (ConstantDereference IntLit.zero) (null_val, hist) astate
    in
    let entry_state =
      let<++> astate = PulseArithmetic.and_positive entry_val astate in
      PulseOperations.write_id ret_id (entry_val, hist) astate
    in
    let exn_state =
      call_may_throw_exception (JavaClassName.from_string "java.io.IOException") model_data astate
    in
    null_state @ entry_state @ exn_state


  (* [java.util.Formatter] constructors that take a file name or a [File] open that file, which stays
     open until [Formatter.close]. Those constructors are skipped, so the formatter was never tracked
     as a resource and not closing it was missed. Constructors that wrap an existing destination are
     left alone. *)
  let formatter_constructor this : model_no_non_disj =
   fun ({callee_procname} as model_data) astate ->
    let opens_file =
      match Procname.get_parameters callee_procname with
      | Procname.Parameter.JavaParameter first :: _ -> (
        match first.Typ.desc with
        | Typ.Tptr ({Typ.desc= Typ.Tstruct (Typ.JavaClass cn)}, _) ->
            let name = JavaClassName.to_string cn in
            String.equal name "java.lang.String" || String.equal name "java.io.File"
        | _ ->
            false )
      | _ ->
          false
    in
    if opens_file then allocate ~exn_class_name:"java.io.IOException" this model_data astate
    else Basic.skip model_data astate


  let formatter_returns_receiver = StringSet.of_list ["format"]

  let formatter_usage_modeled = StringSet.of_list ["flush"; "ioException"; "locale"; "out"]

  (* [Formatter.toString] does not close the formatter and returns a fresh string. Record that
     return value the way an unknown call would, so taint flows through it and keeps the
     [Formatter.toString] expression, but do not havoc the receiver, which would drop the tracked
     resource. *)
  let formatter_to_string args : model_no_non_disj =
   fun {path; callee_procname; location; ret= ret_id, _} astate ->
    let actuals = List.map args ~f:(fun {FuncArg.arg_payload= actual; typ} -> (actual, typ)) in
    let actuals_hists = List.map actuals ~f:(fun ((_, hist), _) -> hist) in
    let reason = CallEvent.SkippedKnownCall callee_procname in
    let ret_addr = AbstractValue.mk_fresh () in
    let hist = ValueHistory.unknown_call reason actuals_hists location path.PathContext.timestamp in
    let astate = PulseOperations.write_id ret_id (ret_addr, hist) astate in
    Decompiler.add_call_source ret_addr reason actuals astate |> Basic.ok_continue


  let writer_resource_usage_modeled = StringSet.of_list ["flush"; "write"]

  (* PrintWriter print/println/printf/format do not throw IOException. Without models,
     Pulse analyzes the JDK bodies and can miss the surrounding resource leak (#2119). *)
  let writer_resource_usage_modeled_do_not_throws =
    StringSet.of_list ["print"; "println"; "printf"; "format"]


  (* [java.io.PrintStream] print/println/writeBytes/checkError do not close the stream and do not
     throw [IOException]. Left unknown, Pulse analyzes the JDK bodies and drops the stream, so not
     closing it is missed. [append], [printf] and [format] return the same stream. *)
  let printstream_usage_modeled_do_not_throw =
    StringSet.of_list ["checkError"; "print"; "println"; "writeBytes"]


  let printstream_returns_receiver = StringSet.of_list ["append"; "format"; "printf"]

  (* [java.util.Scanner] read/query methods do not close the scanner and do not throw checked
     exceptions (any [IOException] from the underlying source is swallowed and exposed via
     [ioException]). Left unknown, any of them makes Pulse drop a scanner that wraps a resource
     such as [FileInputStream], so forgetting [close] is missed. [reset], [skip], [useDelimiter],
     [useLocale] and [useRadix] return the same scanner. *)
  let scanner_usage_modeled =
    StringSet.of_list
      [ "delimiter"
      ; "findAll"
      ; "findInLine"
      ; "findWithinHorizon"
      ; "hasNext"
      ; "hasNextBigDecimal"
      ; "hasNextBigInteger"
      ; "hasNextBoolean"
      ; "hasNextByte"
      ; "hasNextDouble"
      ; "hasNextFloat"
      ; "hasNextInt"
      ; "hasNextLine"
      ; "hasNextLong"
      ; "hasNextShort"
      ; "ioException"
      ; "locale"
      ; "match"
      ; "next"
      ; "nextBigDecimal"
      ; "nextBigInteger"
      ; "nextBoolean"
      ; "nextByte"
      ; "nextDouble"
      ; "nextFloat"
      ; "nextInt"
      ; "nextLine"
      ; "nextLong"
      ; "nextShort"
      ; "radix"
      ; "tokens" ]


  let scanner_returns_receiver =
    StringSet.of_list ["reset"; "skip"; "useDelimiter"; "useLocale"; "useRadix"]


  (* Read-only ZipFile/JarFile accessors. They do not close the archive, and leaving them unknown
     makes Pulse drop the resource as soon as one of them is called (#2106). *)
  let zipfile_usage_modeled =
    StringSet.of_list
      ["entries"; "getComment"; "getEntry"; "getJarEntry"; "getName"; "size"; "stream"]


  (* [ZipFile.getInputStream] and [JarFile.getManifest] read the archive and may throw
     [IOException] without closing it, so an archive that is only closed on the normal path leaks
     when they throw. *)
  let zipfile_usage_modeled_throws_IOException = StringSet.of_list ["getInputStream"; "getManifest"]

  (* [java.util.zip.Deflater] and [java.util.zip.Inflater] hold native zlib memory until [end()]
     (or [close()], since JDK 25) is called. The calls below do not release that memory and do not
     throw checked exceptions. Left unknown, any of them makes Pulse stop tracking the codec.
     [Inflater.inflate] is modeled separately because it throws [DataFormatException]. *)
  let zip_codec_usage_modeled =
    StringSet.of_list
      [ "deflate"
      ; "finish"
      ; "finished"
      ; "getAdler"
      ; "getBytesRead"
      ; "getBytesWritten"
      ; "getRemaining"
      ; "getTotalIn"
      ; "getTotalOut"
      ; "needsDictionary"
      ; "needsInput"
      ; "reset"
      ; "setDictionary"
      ; "setInput"
      ; "setLevel"
      ; "setStrategy" ]


  let zip_codec_release = StringSet.of_list ["close"; "end"]

  (* [SeekableByteChannel] reads, writes and repositions. None of them closes the channel, and the
     ones below may throw [IOException]. Left unknown, any of them makes Pulse drop a channel
     returned by [Files.newByteChannel] or [FileChannel.open]. [size], [transferTo] and
     [transferFrom] are not included: channels from [getChannel] delegate to a stream, and modeling
     those calls changes which delegated stream is still tracked in the existing tests. *)
  let byte_channel_usage_modeled_throws_IOException =
    StringSet.of_list ["position"; "read"; "truncate"; "write"]


  let byte_channel_usage_modeled = StringSet.of_list ["isOpen"]

  (* [java.net.DatagramSocket] (and [MulticastSocket]) holds a native socket until [close]. [send],
     [receive], [connect] and [bind] do not close it and may throw [IOException]. Left unknown, any
     of them makes Pulse drop the socket, so a socket that is never closed is not reported.
     [disconnect] and the accessors below do not throw checked exceptions. *)
  let datagram_socket_usage_modeled_throws_IOException =
    StringSet.of_list
      [ "bind"
      ; "connect"
      ; "getBroadcast"
      ; "getOption"
      ; "getReceiveBufferSize"
      ; "getReuseAddress"
      ; "getSendBufferSize"
      ; "getSoTimeout"
      ; "getTrafficClass"
      ; "joinGroup"
      ; "leaveGroup"
      ; "receive"
      ; "send"
      ; "setBroadcast"
      ; "setOption"
      ; "setReceiveBufferSize"
      ; "setReuseAddress"
      ; "setSendBufferSize"
      ; "setSoTimeout"
      ; "setTrafficClass" ]


  let datagram_socket_usage_modeled =
    StringSet.of_list
      [ "disconnect"
      ; "getChannel"
      ; "getInetAddress"
      ; "getLocalAddress"
      ; "getLocalPort"
      ; "getLocalSocketAddress"
      ; "getPort"
      ; "getRemoteSocketAddress"
      ; "isBound"
      ; "isClosed"
      ; "isConnected"
      ; "supportedOptions" ]


  (* [Files.lines], [Files.walk], [Files.find] and [Files.list] return a [Stream] that owns a file
     or directory handle until [BaseStream.close]. Intermediate and terminal operations do not
     close it. Left unknown, any of them removes the allocation attribute, so the leak disappears.
     Intermediate operations are modeled as returning the receiver: a chain such as
     [lines(path).limit(n)] is still the resource [close] must release. *)
  let stream_chain_returns_receiver =
    StringSet.of_list
      [ "asDoubleStream"
      ; "asLongStream"
      ; "boxed"
      ; "distinct"
      ; "dropWhile"
      ; "filter"
      ; "flatMap"
      ; "flatMapToDouble"
      ; "flatMapToInt"
      ; "flatMapToLong"
      ; "limit"
      ; "map"
      ; "mapMulti"
      ; "mapMultiToDouble"
      ; "mapMultiToInt"
      ; "mapMultiToLong"
      ; "mapToDouble"
      ; "mapToInt"
      ; "mapToLong"
      ; "mapToObj"
      ; "onClose"
      ; "parallel"
      ; "peek"
      ; "sequential"
      ; "skip"
      ; "sorted"
      ; "takeWhile"
      ; "unordered" ]


  let stream_usage_modeled =
    StringSet.of_list
      [ "allMatch"
      ; "anyMatch"
      ; "collect"
      ; "count"
      ; "findAny"
      ; "findFirst"
      ; "forEach"
      ; "forEachOrdered"
      ; "isParallel"
      ; "iterator"
      ; "max"
      ; "min"
      ; "noneMatch"
      ; "reduce"
      ; "spliterator"
      ; "toArray"
      ; "toList" ]


  (* [java.nio.channels.Selector.open] returns a selector that owns a native poll handle until
     [close]. [select] and [selectNow] do not close it and may throw [IOException]. The calls below
     do not close it and do not throw checked exceptions. [wakeup] is modeled separately because it
     returns the same selector. Left unknown, any of them makes Pulse drop the selector. *)
  let selector_usage_modeled_throws_IOException = StringSet.of_list ["select"; "selectNow"]

  let selector_usage_modeled = StringSet.of_list ["isOpen"; "keys"; "provider"; "selectedKeys"]

  (* [Pipe.open] allocates the source and sink together. [source] and [sink] return those same
     channels, so closing either reference releases the channel allocated with the pipe. *)
  let pipe_source_field = Fieldname.make PulseOperations.pulse_model_type "__infer_pipe_source"

  let pipe_sink_field = Fieldname.make PulseOperations.pulse_model_type "__infer_pipe_sink"

  (* [read] and [write] do not close the channel and may throw [IOException]. Left unknown, either
     call makes Pulse drop the channel. *)
  let pipe_source_usage_modeled_throws_IOException = StringSet.of_list ["read"]

  let pipe_sink_usage_modeled_throws_IOException = StringSet.of_list ["write"]

  (* [java.nio.channels.SocketChannel.open] and [ServerSocketChannel.open] return a channel that
     owns a native socket until [close], and [ServerSocketChannel.accept] returns a fresh
     [SocketChannel]. The calls below do not close the channel. [bind], [setOption],
     [shutdownInput] and [shutdownOutput] return the same channel and are modeled separately.
     [configureBlocking] and [isBlocking] are declared on [AbstractSelectableChannel], so they are
     matched on [SelectableChannel]. Left unknown, any of them makes Pulse drop the channel. *)
  let socket_channel_usage_modeled_throws_IOException =
    StringSet.of_list
      ["connect"; "finishConnect"; "getLocalAddress"; "getRemoteAddress"; "read"; "write"]


  let server_socket_channel_usage_modeled_throws_IOException = StringSet.of_list ["getLocalAddress"]

  let socket_channel_usage_modeled =
    StringSet.of_list ["isConnected"; "isConnectionPending"; "socket"; "validOps"]


  let socket_channel_returns_receiver =
    StringSet.of_list ["bind"; "setOption"; "shutdownInput"; "shutdownOutput"]


  (* [java.nio.channels.DatagramChannel.open] returns a channel that owns a native socket until
     [close]. The calls below do not close the channel. [bind], [setOption], [disconnect] and
     [configureBlocking] return the same channel and are modeled separately.
     [configureBlocking] and [isBlocking] are declared on [AbstractSelectableChannel], so they are
     matched on [SelectableChannel]. Left unknown, any of them makes Pulse drop the channel. *)
  let datagram_channel_usage_modeled_throws_IOException =
    StringSet.of_list
      ["connect"; "getLocalAddress"; "getRemoteAddress"; "join"; "read"; "receive"; "send"; "write"]


  let datagram_channel_usage_modeled =
    StringSet.of_list
      [ "blockingLock"
      ; "isBlocking"
      ; "isConnected"
      ; "isOpen"
      ; "isRegistered"
      ; "keyFor"
      ; "provider"
      ; "socket"
      ; "validOps" ]


  let datagram_channel_returns_receiver = StringSet.of_list ["bind"; "disconnect"; "setOption"]

  (* [java.nio.channels.AsynchronousFileChannel.open], [AsynchronousSocketChannel.open] and
     [AsynchronousServerSocketChannel.open] return a channel that owns a native file descriptor
     until [close]. The calls below do not close the channel. [read], [write], [lock], [connect] and
     [accept] report I/O failures through the returned [Future] or the completion handler, so they
     do not throw [IOException]. [truncate], [bind], [setOption], [shutdownInput] and
     [shutdownOutput] return the same channel and are modeled separately. Left unknown, any of
     them makes Pulse drop the channel. *)
  let async_channel_usage_modeled_throws_IOException =
    StringSet.of_list ["force"; "getLocalAddress"; "getRemoteAddress"; "size"; "tryLock"]


  let async_channel_usage_modeled =
    StringSet.of_list ["accept"; "connect"; "isOpen"; "lock"; "read"; "write"]


  let async_channel_returns_receiver =
    StringSet.of_list ["bind"; "setOption"; "shutdownInput"; "shutdownOutput"; "truncate"]


  (* [java.nio.file.FileSystems.newFileSystem] returns a fresh [FileSystem] that owns native
     resources (such as an open ZIP/JAR file handle) until [close], and
     [FileSystem.newWatchService] returns a [WatchService] that owns a native watch descriptor
     until [close]. The accessors below do not close the filesystem and do not throw checked
     exceptions. Left unknown, any of them makes Pulse drop the filesystem. *)
  let filesystem_usage_modeled =
    StringSet.of_list
      [ "getFileStores"
      ; "getPath"
      ; "getPathMatcher"
      ; "getRootDirectories"
      ; "getSeparator"
      ; "getUserPrincipalLookupService"
      ; "isOpen"
      ; "isReadOnly"
      ; "provider"
      ; "supportedFileAttributeViews" ]


  (* [java.net.URLClassLoader] holds open JAR/file handles until [close]. The calls below do not
     close the class loader. [loadClass], [getResource] and [getResources] are declared on
     [ClassLoader], so the usage sets are matched on [ClassLoader]. [findClass] and [loadClass]
     may throw [ClassNotFoundException], and [findResources] and [getResources] may throw
     [IOException]. Left unknown, any of them makes Pulse drop the class loader. *)
  let class_loader_usage_modeled_throws_IOException =
    StringSet.of_list ["findResources"; "getResources"]


  let class_loader_usage_modeled_throws_ClassNotFoundException =
    StringSet.of_list ["findClass"; "loadClass"]


  let class_loader_usage_modeled =
    StringSet.of_list ["findResource"; "getResource"; "getResourceAsStream"; "getURLs"]


  (* [java.nio.channels.Pipe.open] returns a pipe whose source and sink channels each own a native
     file descriptor until [close]. [Pipe] itself is not [Closeable], so the pipe value is not the
     resource: the channels allocated here are. [source] and [sink] hand back those channels.
     [open] may throw [IOException] before either channel exists. *)
  let pipe_open : model_no_non_disj =
   fun ({callee_procname; path; location; ret= ret_id, _} as model_data) astate ->
    let desc = Procname.to_simplified_string ~withclass:true callee_procname in
    let alloc_channel class_name =
      let allocator = Attribute.JavaResource (JavaClassName.from_string class_name) in
      Basic.alloc_not_null ~desc allocator None ~initialize:true model_data
    in
    let alloc_state =
      let<**> astate = alloc_channel "java.nio.channels.Pipe$SourceChannel" astate in
      match PulseOperations.read_id ret_id astate with
      | None ->
          Basic.ok_continue astate
      | Some source -> (
          let<**> astate = alloc_channel "java.nio.channels.Pipe$SinkChannel" astate in
          match PulseOperations.read_id ret_id astate with
          | None ->
              Basic.ok_continue astate
          | Some sink -> (
              let<**> astate =
                Basic.alloc_no_leak_not_null ~desc None ~initialize:true model_data astate
              in
              match PulseOperations.read_id ret_id astate with
              | None ->
                  Basic.ok_continue astate
              | Some pipe ->
                  let<*> astate = write_field path pipe_source_field source location pipe astate in
                  let<+> astate = write_field path pipe_sink_field sink location pipe astate in
                  astate ) )
    in
    alloc_state
    @ call_may_throw_exception (JavaClassName.from_string "java.io.IOException") model_data astate


  let pipe_endpoint field pipe : model_no_non_disj =
   fun {path; location; ret= ret_id, _} astate ->
    let<+> astate, _field_addr, channel = load_field path field location pipe astate in
    PulseOperations.write_id ret_id channel astate


  let use ~exn_class_name : model_no_non_disj =
    let exn = JavaClassName.from_string exn_class_name in
    fun model_data astate ->
      Ok (ContinueProgram astate) :: call_may_throw_exception exn model_data astate


  let writer_append this : model_no_non_disj =
    let exn = JavaClassName.from_string "java.IO.IOException" in
    fun model_data astate ->
      let return_this_state =
        Basic.id_first_arg ~desc:"java.io.PrintWriter.append" this model_data astate
      in
      let throw_IOException_state = call_may_throw_exception exn model_data astate in
      return_this_state @ throw_IOException_state


  let release this : model_no_non_disj =
   fun model_data astate ->
    PulseOperations.java_resource_release ~recursive:true (fst this) astate
    |> use ~exn_class_name:"java.io.IOException" model_data


  let release_this_only this : model_no_non_disj =
   fun model_data astate ->
    PulseOperations.java_resource_release ~recursive:false (fst this) astate
    |> use ~exn_class_name:"java.io.IOException" model_data


  (* Releases the resource without an exceptional path, for [Deflater.end] and [Inflater.end], which
     do not throw checked exceptions. *)
  let release_no_exception this : model_no_non_disj =
   fun _ astate ->
    PulseOperations.java_resource_release ~recursive:false (fst this) astate |> Basic.ok_continue
end

module Collection = struct
  let pkg_name = "java.util"

  let class_name = "Collection"

  let fst_field = mk_java_field pkg_name class_name "__infer_model_backing_collection_fst"

  let snd_field = mk_java_field pkg_name class_name "__infer_model_backing_collection_snd"

  let is_empty_field = mk_java_field pkg_name class_name "__infer_model_backing_collection_empty"

  let init ~desc this : model_no_non_disj =
   fun {path; location} astate ->
    let event = Hist.call_event path location desc in
    let fresh_val = (AbstractValue.mk_fresh (), Hist.single_event event) in
    let is_empty_value = AbstractValue.mk_fresh () in
    let init_value = AbstractValue.mk_fresh () in
    (* The two internal fields are initially set to null *)
    let<*> astate =
      write_field path fst_field (init_value, Hist.single_event event) location fresh_val astate
    in
    let<*> astate =
      write_field path snd_field (init_value, Hist.single_event event) location fresh_val astate
    in
    (* The empty field is initially set to true *)
    let<*> astate =
      write_field path is_empty_field
        (is_empty_value, Hist.single_event event)
        location fresh_val astate
    in
    let<**> astate =
      PulseOperations.write_deref path location ~ref:this ~obj:fresh_val astate
      >>>= PulseArithmetic.and_eq_int init_value IntLit.zero
      >>== PulseArithmetic.and_eq_int is_empty_value IntLit.one
    in
    astate |> Basic.ok_continue


  let add_common ~desc coll new_elem ?new_val : model_no_non_disj =
   fun {path; location; ret= ret_id, _} astate ->
    let event = Hist.call_event path location desc in
    let ret_value = AbstractValue.mk_fresh () in
    let<*> astate, coll_val =
      PulseOperations.eval_access path Read location coll Dereference astate
    in
    (* reads fst_field from collection *)
    let<*> astate, _, (fst_val, _) = load_field path fst_field location coll_val astate in
    (* mark the remove element as always reachable *)
    let astate = PulseOperations.always_reachable fst_val astate in
    (* in maps, every new value is marked as always reachable *)
    let astate =
      Option.value_map new_val ~default:astate ~f:(fun (obj, _) ->
          PulseOperations.always_reachable obj astate )
    in
    (* reads snd_field from collection *)
    let<*> astate, snd_addr, snd_val = load_field path snd_field location coll_val astate in
    (* fst_field takes value stored in snd_field *)
    let<*> astate = write_field path fst_field snd_val location coll_val astate in
    (* snd_field takes new value given *)
    let<*> astate = PulseOperations.write_deref path location ~ref:snd_addr ~obj:new_elem astate in
    (* Collection.add returns a boolean, in this case the return always has value one *)
    let<**> astate =
      PulseArithmetic.and_eq_int ret_value IntLit.one astate
      >>|| PulseOperations.write_id ret_id (ret_value, Hist.single_event event)
    in
    (* empty field set to false if the collection was empty *)
    let<*> astate, _, (is_empty_val, hist) =
      load_field path is_empty_field location coll_val astate
    in
    if PulseArithmetic.is_known_zero astate is_empty_val then astate |> Basic.ok_continue
    else
      let is_empty_new_val = AbstractValue.mk_fresh () in
      let<**> astate =
        write_field path is_empty_field
          (is_empty_new_val, Hist.add_event event hist)
          location coll_val astate
        >>>= PulseArithmetic.and_eq_int is_empty_new_val IntLit.zero
      in
      astate |> Basic.ok_continue


  let add ~desc coll new_elem : model_no_non_disj = add_common ~desc coll new_elem

  let put ~desc coll new_elem new_val : model_no_non_disj = add_common ~desc coll new_elem ~new_val

  let update path coll new_val new_val_hist event location ret_id astate =
    (* case0: element not present in collection *)
    let<*> astate, coll_val =
      PulseOperations.eval_access path Read location coll Dereference astate
    in
    let<*> astate, _, fst_val = load_field path fst_field location coll_val astate in
    let<*> astate, _, snd_val = load_field path snd_field location coll_val astate in
    let is_empty_val = AbstractValue.mk_fresh () in
    let<*> astate' =
      write_field path is_empty_field
        (is_empty_val, Hist.single_event event)
        location coll_val astate
    in
    (* case1: fst_field is updated *)
    let astate1 =
      write_field path fst_field (new_val, Hist.add_event event new_val_hist) location coll astate'
      >>| PulseOperations.write_id ret_id fst_val
      |> Basic.map_continue
    in
    (* case2: snd_field is updated *)
    let astate2 =
      write_field path snd_field (new_val, Hist.add_event event new_val_hist) location coll astate'
      >>| PulseOperations.write_id ret_id snd_val
      |> Basic.map_continue
    in
    [Ok (Basic.continue astate); astate1; astate2]


  let set coll (new_val, new_val_hist) : model_no_non_disj =
   fun {path; location; ret= ret_id, _} astate ->
    let event = Hist.call_event path location "Collection.set()" in
    update path coll new_val new_val_hist event location ret_id astate


  let remove_at path ~desc coll location ret_id astate =
    let event = Hist.call_event path location desc in
    let new_val = AbstractValue.mk_fresh () in
    let<**> astate = PulseArithmetic.and_eq_int new_val IntLit.zero astate in
    update path coll new_val ValueHistory.epoch event location ret_id astate


  (* Auxiliary function that updates the state by:
     (1) assuming that value to be removed is equal to field value
     (2) assigning field to null value
     Collection.remove should return a boolean. In this case, the return val is one *)
  let remove_elem_found path coll_val elem field_addr field_val ret_id location event astate =
    let null_val = AbstractValue.mk_fresh () in
    let ret_val = AbstractValue.mk_fresh () in
    let is_empty_val = AbstractValue.mk_fresh () in
    let=* astate =
      write_field path is_empty_field
        (is_empty_val, Hist.single_event event)
        location coll_val astate
    in
    let** astate =
      PulseArithmetic.and_eq_int null_val IntLit.zero astate
      >>== PulseArithmetic.and_eq_int ret_val IntLit.one
    in
    let+* astate =
      PulseArithmetic.prune_binop ~negated:false Binop.Eq (AbstractValueOperand elem)
        (AbstractValueOperand field_val) astate
    in
    let+ astate =
      PulseOperations.write_deref path location ~ref:field_addr
        ~obj:(null_val, Hist.single_event event)
        astate
    in
    PulseOperations.write_id ret_id (ret_val, Hist.single_event event) astate


  let remove_obj path ~desc coll (elem, _) location ret_id astate =
    let event = Hist.call_event path location desc in
    let<*> astate, coll_val =
      PulseOperations.eval_access path Read location coll Dereference astate
    in
    let<*> astate, fst_addr, (fst_val, _) = load_field path fst_field location coll_val astate in
    let<*> astate, snd_addr, (snd_val, _) = load_field path snd_field location coll_val astate in
    (* case1: given element is equal to fst_field *)
    let astate1 =
      remove_elem_found path coll_val elem fst_addr fst_val ret_id location event astate
      >>|| ExecutionDomain.continue
    in
    (* case2: given element is equal to snd_field *)
    let astate2 =
      remove_elem_found path coll_val elem snd_addr snd_val ret_id location event astate
      >>|| ExecutionDomain.continue
    in
    (* case 3: given element is not equal to the fst AND not equal to the snd *)
    let astate3 =
      PulseArithmetic.prune_binop ~negated:true Binop.Eq (AbstractValueOperand elem)
        (AbstractValueOperand fst_val) astate
      >>== PulseArithmetic.prune_binop ~negated:true Binop.Eq (AbstractValueOperand elem)
             (AbstractValueOperand snd_val)
      >>|| ExecutionDomain.continue
    in
    SatUnsat.to_list astate1 @ SatUnsat.to_list astate2 @ SatUnsat.to_list astate3


  let remove ~desc args : model_no_non_disj =
   fun {path; location; ret= ret_id, _} astate ->
    match args with
    | [{FuncArg.arg_payload= coll_arg}; {FuncArg.arg_payload= elem_arg; typ}] -> (
      match typ.desc with
      | Tint _ ->
          (* Case of remove(int index) *)
          remove_at path ~desc coll_arg location ret_id astate
      | _ ->
          (* Case of remove(Object o) *)
          remove_obj path ~desc coll_arg elem_arg location ret_id astate )
    | _ ->
        astate |> Basic.ok_continue


  let is_empty ~desc coll : model_no_non_disj =
   fun {path; location; ret= ret_id, _} astate ->
    let event = Hist.call_event path location desc in
    let<*> astate, coll_val =
      PulseOperations.eval_access path Read location coll Dereference astate
    in
    let<*> astate, _, (is_empty_val, hist) =
      load_field path is_empty_field location coll_val astate
    in
    PulseOperations.write_id ret_id (is_empty_val, Hist.add_event event hist) astate
    |> Basic.ok_continue


  let clear ~desc coll : model_no_non_disj =
   fun {path; location} astate ->
    let hist = Hist.single_call path location desc in
    let null_val = AbstractValue.mk_fresh () in
    let is_empty_val = AbstractValue.mk_fresh () in
    let<*> astate, coll_val =
      PulseOperations.eval_access path Read location coll Dereference astate
    in
    let<*> astate = write_field path fst_field (null_val, hist) location coll_val astate in
    let<*> astate = write_field path snd_field (null_val, hist) location coll_val astate in
    let<*> astate = write_field path is_empty_field (is_empty_val, hist) location coll_val astate in
    let<++> astate =
      PulseArithmetic.and_eq_int null_val IntLit.zero astate
      >>== PulseArithmetic.and_eq_int is_empty_val IntLit.one
    in
    astate


  (* Auxiliary function that changes the state by
     (1) assuming that internal is_empty field has value one
     (2) in such case we can return 0 *)
  let get_elem_coll_is_empty path is_empty_val is_empty_expected_val event location ret_id astate =
    let not_found_val = AbstractValue.mk_fresh () in
    let++ astate =
      PulseArithmetic.prune_binop ~negated:false Binop.Eq (AbstractValueOperand is_empty_val)
        (AbstractValueOperand is_empty_expected_val) astate
      >>== PulseArithmetic.and_eq_int not_found_val IntLit.zero
      >>== PulseArithmetic.and_eq_int is_empty_expected_val IntLit.one
    in
    let hist = Hist.single_event event in
    let astate = PulseOperations.write_id ret_id (not_found_val, hist) astate in
    PulseOperations.invalidate path
      (StackAddress (Var.of_id ret_id, hist))
      location (ConstantDereference IntLit.zero)
      (not_found_val, Hist.single_event event)
      astate


  (* Auxiliary function that splits the state into three, considering the case that
     the internal is_empty field is not known to have value 1 *)
  let get_elem_coll_not_known_empty elem found_val fst_val snd_val astate =
    (* case 1: given element is not equal to the fst AND not equal to the snd *)
    let astate1 =
      PulseArithmetic.prune_binop ~negated:true Eq (AbstractValueOperand elem)
        (AbstractValueOperand fst_val) astate
      >>== PulseArithmetic.prune_binop ~negated:true Eq (AbstractValueOperand elem)
             (AbstractValueOperand snd_val)
      >>|| ExecutionDomain.continue
    in
    (* case 2: given element is equal to fst_field *)
    let astate2 =
      PulseArithmetic.and_positive found_val astate
      >>== PulseArithmetic.prune_binop ~negated:false Eq (AbstractValueOperand elem)
             (AbstractValueOperand fst_val)
      >>|| ExecutionDomain.continue
    in
    (* case 3: given element is equal to snd_field *)
    let astate3 =
      PulseArithmetic.and_positive found_val astate
      >>== PulseArithmetic.prune_binop ~negated:false Eq (AbstractValueOperand elem)
             (AbstractValueOperand snd_val)
      >>|| ExecutionDomain.continue
    in
    SatUnsat.to_list astate1 @ SatUnsat.to_list astate2 @ SatUnsat.to_list astate3


  let get ~desc coll (elem, _) : model_no_non_disj =
   fun {path; location; ret= ret_id, _} astate ->
    let event = Hist.call_event path location desc in
    let<*> astate, coll_val =
      PulseOperations.eval_access path Read location coll Dereference astate
    in
    let<*> astate, _, (is_empty_val, _) = load_field path is_empty_field location coll_val astate in
    (* case 1: collection is empty *)
    let true_val = AbstractValue.mk_fresh () in
    let astate1 =
      get_elem_coll_is_empty path is_empty_val true_val event location ret_id astate
      >>|| ExecutionDomain.continue
    in
    (* case 2: collection is not known to be empty *)
    let found_val = AbstractValue.mk_fresh () in
    let astates2 =
      let<*> astate2, _, (fst_val, _) = load_field path fst_field location coll_val astate in
      let<*> astate2, _, (snd_val, _) = load_field path snd_field location coll_val astate2 in
      let<**> astate2 =
        PulseArithmetic.prune_binop ~negated:true Binop.Eq (AbstractValueOperand is_empty_val)
          (AbstractValueOperand true_val) astate2
        >>== PulseArithmetic.and_eq_int true_val IntLit.one
        >>|| PulseOperations.write_id ret_id (found_val, Hist.single_event event)
      in
      get_elem_coll_not_known_empty elem found_val fst_val snd_val astate2
    in
    SatUnsat.to_list astate1 @ astates2
end

module Integer = struct
  let internal_int = mk_java_field "java.lang" "Integer" "__infer_model_backing_int"

  let init this init_value : model =
    let open DSL.Syntax in
    start_model @@ fun () -> store_field ~ref:this internal_int init_value


  let equals this arg : model =
    let open DSL.Syntax in
    start_model
    @@ fun () ->
    let* this_int = load_access this (FieldAccess internal_int) in
    let* arg_int = load_access arg (FieldAccess internal_int) in
    let* res = binop Eq this_int arg_int in
    assign_ret res


  let int_val this : model =
    let open DSL.Syntax in
    start_model
    @@ fun () ->
    let* this_int = load_access this (FieldAccess internal_int) in
    assign_ret this_int


  let value_of init_value : model =
    let open DSL.Syntax in
    start_model
    @@ fun () ->
    let* res = fresh () in
    let* () = lift_to_monad (init res init_value) in
    assign_ret res
end

module Boolean = struct
  let internal_boolean = mk_java_field "java.lang" "Boolean" "__infer_model_backing_boolean"

  let init this init_value : model =
    let open DSL.Syntax in
    start_model @@ fun () -> store_field ~ref:this internal_boolean init_value


  let equals this arg : model =
    let open DSL.Syntax in
    start_model
    @@ fun () ->
    let* this_boolean = load_access this (FieldAccess internal_boolean) in
    let* arg_boolean = load_access arg (FieldAccess internal_boolean) in
    let* res = binop Eq this_boolean arg_boolean in
    assign_ret res


  let boolean_val this : model =
    let open DSL.Syntax in
    start_model
    @@ fun () ->
    let* this_bool = load_access this (FieldAccess internal_boolean) in
    assign_ret this_bool


  let value_of init_value : model =
    let open DSL.Syntax in
    start_model
    @@ fun () ->
    let* res = fresh () in
    let* () = lift_to_monad (init res init_value) in
    assign_ret res
end

module Optional = struct
  let internal_value = mk_java_field "java.util" "Optional" "__infer_model_backing_optional"

  let init this init_value : model =
    let open DSL.Syntax in
    start_model @@ fun () -> store_field ~ref:this internal_value init_value


  let of_ init_value : model =
    let open DSL.Syntax in
    start_model
    @@ fun () ->
    let* res = fresh () in
    let* () = lift_to_monad (init res init_value) in
    assign_ret res


  let get this : model =
    let open DSL.Syntax in
    start_model
    @@ fun () ->
    let* value = load_access this (FieldAccess internal_value) in
    assign_ret value
end

module Preconditions = struct
  let check_not_null (address, hist) : model_no_non_disj =
   fun {location; path; ret= ret_id, _} astate ->
    let event = Hist.call_event path location "Preconditions.checkNotNull" in
    let<++> astate = PulseArithmetic.prune_positive address astate in
    PulseOperations.write_id ret_id (address, Hist.add_event event hist) astate


  let check_state_argument (address, _) : model_no_non_disj =
   fun _ astate ->
    let<++> astate = PulseArithmetic.prune_positive address astate in
    astate
end

module File = struct
  (* [java.io.File.list] and [listFiles], including the filter overloads, return null when [this]
     does not denote a directory or an I/O error occurs. That null comes from a native call, so
     leaving the methods unknown misses the dereference (#2109). *)
  let nullable_listing = StringSet.of_list ["list"; "listFiles"]

  let list_dir : model_no_non_disj =
   fun {callee_procname; path; location; ret= ret_id, _} astate ->
    let desc = Procname.to_simplified_string ~withclass:true callee_procname in
    let event = Hist.call_event path location desc in
    let hist = Hist.single_event event in
    let null_val = AbstractValue.mk_fresh () in
    let arr_val = AbstractValue.mk_fresh () in
    let null_state =
      let<++> astate = PulseArithmetic.and_eq_int null_val IntLit.zero astate in
      let astate = PulseOperations.write_id ret_id (null_val, hist) astate in
      PulseOperations.invalidate path
        (StackAddress (Var.of_id ret_id, hist))
        location (ConstantDereference IntLit.zero) (null_val, hist) astate
    in
    let arr_state =
      let<++> astate = PulseArithmetic.and_positive arr_val astate in
      PulseOperations.write_id ret_id (arr_val, hist) astate
    in
    null_state @ arr_state
end

let assertion_error _ : model =
  let open DSL.Syntax in
  start_model @@ fun () -> report_assert_error


let non_static_method name1 (_, procname) name2 =
  (not (Procname.is_java_static_method procname)) && String.equal name1 name2


let matchers : matcher list =
  let open ProcnameDispatcher.Call in
  let pushback_modeled =
    StringSet.of_list
      ["add"; "addAll"; "append"; "delete"; "remove"; "replace"; "poll"; "put"; "putAll"]
  in
  let cpp_push_back_without_desc vector : model_no_non_disj =
   fun ({callee_procname} as model_data) astate ->
    Cplusplus.Vector.push_back vector ~desc:(Procname.to_string callee_procname) model_data astate
  in
  let map_context_tenv f (x, _) = f x in
  [ +BuiltinDecl.(match_builtin __java_throw) <>--> throw |> with_non_disj
  ; +BuiltinDecl.(match_builtin __unwrap_exception)
    <>$ capt_arg_payload
    $--> Basic.id_first_arg ~desc:"unwrap_exception"
    |> with_non_disj
  ; +BuiltinDecl.(match_builtin __set_file_attribute) <>$ any_arg $--> Basic.skip |> with_non_disj
  ; +BuiltinDecl.(match_builtin __set_mem_attribute) <>$ any_arg $--> Basic.skip |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          ["java.io.FileInputStream"; "java.io.FileOutputStream"; "java.io.RandomAccessFile"] )
    &:: "<init>" <>$ capt_arg_payload
    $+...$--> Resource.allocate ~exn_class_name:"java.io.FileNotFoundException"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          ["java.io.PipedInputStream"; "java.io.PipedOutputStream"] )
    &:: "<init>" <>$ capt_arg_payload
    $+...$--> Resource.allocate ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of ["java.io.PipedReader"; "java.io.PipedWriter"])
    &:: "<init>" <>$ capt_arg_payload
    $--> (fun this -> Resource.allocate this)
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          [ "java.io.PipedInputStream"
          ; "java.io.PipedOutputStream"
          ; "java.io.PipedReader"
          ; "java.io.PipedWriter" ] )
    &:: "connect" <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of ["java.net.ServerSocket"; "java.net.Socket"])
    &:: "<init>" <>$ capt_arg_payload
    $+...$--> Resource.allocate ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.net.DatagramSocket")
    &:: "<init>" <>$ capt_arg_payload
    $+...$--> Resource.allocate ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.net.DatagramSocket")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.datagram_socket_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.net.DatagramSocket")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.datagram_socket_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.net.URLClassLoader")
    &:: "<init>" <>$ capt_arg_payload
    $+...$--> (fun this -> Resource.allocate this)
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.net.URLClassLoader")
    &:: "newInstance"
    <>--> Resource.allocate_returned_no_exception "java.net.URLClassLoader"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.lang.ClassLoader")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.class_loader_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.lang.ClassLoader")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.class_loader_usage_modeled_throws_ClassNotFoundException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.lang.ClassNotFoundException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.lang.ClassLoader")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.class_loader_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          ["java.io.FileInputStream"; "java.io.FileOutputStream"; "java.io.RandomAccessFile"] )
    &:: "getChannel" <>$ capt_arg_payload $--> Resource.get_channel |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.RandomAccessFile")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.random_access_file_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.zip.ZipFile")
    &:: "<init>" <>$ capt_arg_payload
    $+...$--> Resource.allocate ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Formatter")
    &:: "<init>" <>$ capt_arg_payload $+...$--> Resource.formatter_constructor |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Formatter")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.formatter_returns_receiver)
    <>$ capt_arg_payload
    $+...$--> Basic.id_first_arg ~desc:"java.util.Formatter"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Formatter")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.formatter_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Formatter")
    &:: "toString" &++> Resource.formatter_to_string |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.zip.ZipFile")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.zipfile_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.zip.ZipFile")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.zipfile_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.zip.ZipInputStream")
    &:: "getNextEntry" <>$ any_arg $+...$--> Resource.zip_next_entry |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.jar.JarInputStream")
    &:: "getNextJarEntry" <>$ any_arg $+...$--> Resource.zip_next_entry |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          ["java.util.zip.ZipInputStream"; "java.util.zip.ZipOutputStream"] )
    &:: "closeEntry" <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.zip.ZipOutputStream")
    &:: "putNextEntry" <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of ["java.util.zip.Deflater"; "java.util.zip.Inflater"])
    &:: "<init>" <>$ capt_arg_payload
    $+...$--> (fun this -> Resource.allocate this)
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of ["java.util.zip.Deflater"; "java.util.zip.Inflater"])
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.zip_codec_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.zip.Inflater")
    &:: "inflate" <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.util.zip.DataFormatException"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of ["java.util.zip.Deflater"; "java.util.zip.Inflater"])
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.zip_codec_release)
    <>$ capt_arg_payload $--> Resource.release_no_exception |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.net.Socket")
    &:: "getOutputStream" <>$ capt_arg_payload
    $--> Resource.socket_stream ~stream_class_name:"java.io.OutputStream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.net.Socket")
    &:: "getInputStream" <>$ capt_arg_payload
    $--> Resource.socket_stream ~stream_class_name:"java.io.InputStream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.net.ServerSocket")
    &:: "accept"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.net.Socket"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          [ "java.io.ObjectInputStream"
          ; "java.io.ObjectOutputStream"
          ; "java.util.jar.JarInputStream"
          ; "java.util.jar.JarOutputStream"
          ; "java.util.zip.GZIPInputStream"
          ; "java.util.zip.GZIPOutputStream" ] )
    &:: "<init>" <>$ capt_arg_payload $+ capt_arg_payload
    $+...$--> Resource.allocate_with_delegation ~exn_class_name:"java.io.IOException" ()
    |> with_non_disj
  ; +map_context_tenv (* <init> that does not throw exceptions *)
       (PatternMatch.Java.implements_one_of
          [ "java.io.BufferedInputStream"
          ; "java.io.BufferedOutputStream"
          ; "java.io.DataInputStream"
          ; "java.io.DataOutputStream"
          ; "java.io.FilterInputStream"
          ; "java.io.FilterOutputStream"
          ; "java.io.PushbackInputStream"
          ; "java.io.Reader"
          ; "java.io.Writer"
          ; "java.security.DigestInputStream"
          ; "java.security.DigestOutputStream"
          ; "java.util.Scanner"
          ; "java.util.zip.CheckedInputStream"
          ; "java.util.zip.CheckedOutputStream"
          ; "java.util.zip.DeflaterInputStream"
          ; "java.util.zip.DeflaterOutputStream"
          ; "java.util.zip.InflaterInputStream"
          ; "java.util.zip.InflaterOutputStream"
          ; "javax.crypto.CipherInputStream"
          ; "javax.crypto.CipherOutputStream" ] )
    &:: "<init>" <>$ capt_arg_payload $+ capt_arg_payload
    $+...$--> Resource.allocate_with_delegation ()
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "newInputStream"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.io.InputStream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "newOutputStream"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.io.OutputStream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "newBufferedReader"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.io.BufferedReader"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "newBufferedWriter"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.io.BufferedWriter"
    |> with_non_disj
    (* [Files.newByteChannel] and [FileChannel.open] return a fresh channel without a modeled
     constructor, so the channel was never tracked (same gap as the stream factories, #2110). *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "newByteChannel"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.SeekableByteChannel"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.FileChannel")
    &:: "open"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.FileChannel"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.SeekableByteChannel")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.byte_channel_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.SeekableByteChannel")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.byte_channel_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
    (* [Selector.open] returns a fresh selector that owns a native poll handle until [close]. It
       does not go through a modeled constructor, so the selector was never tracked (same gap as
       [FileChannel.open]). [select] and [selectNow] may throw [IOException] without closing it.
       [wakeup] returns the same selector. [keys], [selectedKeys], [isOpen] and [provider] do not
       close it either. Left unknown, any of them makes Pulse drop the selector. *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Selector")
    &:: "open"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.Selector"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Selector")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.selector_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Selector")
    &:: "wakeup" <>$ capt_arg_payload
    $--> Basic.id_first_arg ~desc:"java.nio.channels.Selector.wakeup"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Selector")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.selector_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
    (* [Pipe.open] returns a pipe whose source and sink channels own native file descriptors until
       [close]. [Pipe] is not [Closeable] and [open] does not go through a modeled constructor, so
       the channels were never tracked (same gap as [Selector.open]). [source] and [sink] return
       the channels allocated by [open]. [read] and [write] may throw [IOException] without closing
       the channel. Left unknown, any of them makes Pulse drop the channel. *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Pipe")
    &:: "open" <>--> Resource.pipe_open |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Pipe")
    &:: "source" <>$ capt_arg_payload
    $--> Resource.pipe_endpoint Resource.pipe_source_field
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Pipe")
    &:: "sink" <>$ capt_arg_payload
    $--> Resource.pipe_endpoint Resource.pipe_sink_field
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Pipe$SourceChannel")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.pipe_source_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.Pipe$SinkChannel")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.pipe_sink_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
    (* [SocketChannel.open] and [ServerSocketChannel.open] return a fresh channel that owns a
       native socket until [close], and [ServerSocketChannel.accept] returns a fresh
       [SocketChannel]. None of them goes through a modeled constructor, so the channel was never
       tracked (same gap as [Selector.open]). [bind], [configureBlocking], [setOption],
       [shutdownInput] and [shutdownOutput] return the same channel. [connect], [read], [write] and
       the other calls below do not close it either. Left unknown, any of them makes Pulse drop the
       channel. *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.SocketChannel")
    &:: "open"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.SocketChannel"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.ServerSocketChannel")
    &:: "open"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.ServerSocketChannel"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.ServerSocketChannel")
    &:: "accept"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.SocketChannel"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.SocketChannel")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.socket_channel_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.ServerSocketChannel")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.server_socket_channel_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          ["java.nio.channels.ServerSocketChannel"; "java.nio.channels.SocketChannel"] )
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.socket_channel_returns_receiver )
    <>$ capt_arg_payload
    $+...$--> Basic.id_first_arg ~desc:"java.nio.channels.SocketChannel"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          ["java.nio.channels.ServerSocketChannel"; "java.nio.channels.SocketChannel"] )
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.socket_channel_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
    (* [AsynchronousFileChannel.open], [AsynchronousSocketChannel.open] and
       [AsynchronousServerSocketChannel.open] return a fresh channel that owns a native file
       descriptor until [close]. None of them goes through a modeled constructor, so the channel was
       never tracked (same gap as [SocketChannel.open]). [truncate], [bind], [setOption],
       [shutdownInput] and [shutdownOutput] return the same channel. [read], [write], [connect],
       [accept] and the other calls below do not close it either. Left unknown, any of them makes
       Pulse drop the channel. *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.AsynchronousFileChannel")
    &:: "open"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.AsynchronousFileChannel"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.AsynchronousSocketChannel")
    &:: "open"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.AsynchronousSocketChannel"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements "java.nio.channels.AsynchronousServerSocketChannel")
    &:: "open"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.AsynchronousServerSocketChannel"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          [ "java.nio.channels.AsynchronousFileChannel"
          ; "java.nio.channels.AsynchronousServerSocketChannel"
          ; "java.nio.channels.AsynchronousSocketChannel" ] )
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.async_channel_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          [ "java.nio.channels.AsynchronousFileChannel"
          ; "java.nio.channels.AsynchronousServerSocketChannel"
          ; "java.nio.channels.AsynchronousSocketChannel" ] )
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.async_channel_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv
       (PatternMatch.Java.implements_one_of
          [ "java.nio.channels.AsynchronousFileChannel"
          ; "java.nio.channels.AsynchronousServerSocketChannel"
          ; "java.nio.channels.AsynchronousSocketChannel" ] )
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.async_channel_returns_receiver)
    <>$ capt_arg_payload
    $+...$--> Basic.id_first_arg ~desc:"java.nio.channels.AsynchronousChannel"
    |> with_non_disj
    (* [DatagramChannel.open] returns a fresh channel that owns a native socket until [close]. It
       does not go through a modeled constructor, so the channel was never tracked (same gap as
       [Selector.open]). [bind], [connect], [disconnect], [setOption] and [configureBlocking] return
       the same channel. [send], [receive], [read], [write] and the other calls below do not close
       it either. Left unknown, any of them makes Pulse drop the channel. *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.DatagramChannel")
    &:: "open"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.channels.DatagramChannel"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.DatagramChannel")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.datagram_channel_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.DatagramChannel")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.datagram_channel_returns_receiver )
    <>$ capt_arg_payload
    $+...$--> Basic.id_first_arg ~desc:"java.nio.channels.DatagramChannel"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.DatagramChannel")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.datagram_channel_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.SelectableChannel")
    &:: "configureBlocking" <>$ capt_arg_payload
    $+...$--> Basic.id_first_arg ~desc:"java.nio.channels.SelectableChannel.configureBlocking"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.channels.SelectableChannel")
    &:: "isBlocking" <>$ any_arg $+...$--> Basic.skip |> with_non_disj
    (* [Files.newDirectoryStream] returns a fresh directory stream that holds an open directory
       handle until [close]. It does not go through a modeled constructor, so the stream was never
       tracked (same gap as the other [Files] factories, #2110). *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "newDirectoryStream"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.file.DirectoryStream"
    |> with_non_disj
    (* [FileSystems.newFileSystem] returns a fresh [FileSystem] (e.g. a ZIP filesystem) that owns
       native handles until [close], and [FileSystem.newWatchService] returns a [WatchService] that
       owns a native OS watch descriptor until [close]. Neither goes through a modeled constructor,
       so Pulse never tracked them. [FileSystems.getDefault] and [FileSystems.getFileSystem] are
       intentionally not modeled because they return an existing filesystem. *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.FileSystems")
    &:: "newFileSystem"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.file.FileSystem"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.FileSystem")
    &:: "newWatchService"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException"
            "java.nio.file.WatchService"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.FileSystem")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.filesystem_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.WatchService")
    &:: "take" <>$ any_arg
    $--> Resource.use ~exn_class_name:"java.lang.InterruptedException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.WatchService")
    &:: "poll" <>$ any_arg $--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.WatchService")
    &:: "poll" <>$ any_arg $+ any_arg $+ any_arg
    $--> Resource.use ~exn_class_name:"java.lang.InterruptedException"
    |> with_non_disj
    (* [Files.lines], [Files.walk], [Files.find] and [Files.list] return a fresh stream without a
       modeled constructor, so the stream was never tracked (same gap as the other [Files]
       factories, #2110). [BaseStream.close] is [AutoCloseable], not [Closeable], so the existing
       [close] model does not release it. *)
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "lines"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.util.stream.Stream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "walk"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.util.stream.Stream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "find"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.util.stream.Stream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.nio.file.Files")
    &:: "list"
    <>--> Resource.allocate_returned ~exn_class_name:"java.io.IOException" "java.util.stream.Stream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.stream.BaseStream")
    &:: "close" <>$ capt_arg_payload $--> Resource.release_no_exception |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.stream.BaseStream")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.stream_chain_returns_receiver)
    <>$ capt_arg_payload
    $+...$--> Basic.id_first_arg ~desc:"java.util.stream.BaseStream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.stream.BaseStream")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.stream_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.sql.DriverManager")
    &:: "getConnection"
    <>--> Resource.allocate_returned ~exn_class_name:"java.sql.SQLException" "java.sql.Connection"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.sql.Connection")
    &:: "close" <>$ capt_arg_payload $--> Resource.release |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.sql.Connection")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.jdbc_connection_usage_modeled)
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.sql.SQLException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.OutputStream")
    &::+ non_static_method "write" <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.OutputStream")
    &:: "flush" <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.InputStream")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.inputstream_resource_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.InputStream")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.inputstream_resource_usage_modeled_do_not_throws )
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.ObjectInputStream")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.object_input_stream_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.ObjectInputStream")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.object_input_stream_usage_modeled )
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.ObjectOutputStream")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.object_output_stream_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.BufferedReader")
    &:: "readLine" <>$ any_arg $+...$--> Resource.read_line |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.File")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str File.nullable_listing)
    <>$ any_arg $+...$--> File.list_dir |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.Reader")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.reader_resource_usage_modeled_throws_IOException )
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.Reader")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.reader_resource_usage_modeled_do_not_throws )
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.Writer")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.writer_resource_usage_modeled)
    <>$ any_arg
    $+...$--> Resource.use ~exn_class_name:"java.io.IOException"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.Writer")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.writer_resource_usage_modeled_do_not_throws )
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.Writer")
    &:: "append" <>$ capt_arg_payload $+...$--> Resource.writer_append |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.PrintStream")
    &::+ (fun _ proc_name_str ->
    StringSet.mem proc_name_str Resource.printstream_usage_modeled_do_not_throw )
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.PrintStream")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.printstream_returns_receiver)
    <>$ capt_arg_payload
    $+...$--> Basic.id_first_arg ~desc:"java.io.PrintStream"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Scanner")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.scanner_usage_modeled)
    <>$ any_arg $+...$--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Scanner")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str Resource.scanner_returns_receiver)
    <>$ capt_arg_payload
    $+...$--> Basic.id_first_arg ~desc:"java.util.Scanner"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.io.Closeable")
    &:: "close" <>$ capt_arg_payload $--> Resource.release |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "com.google.common.io.Closeables")
    &:: "close" <>$ capt_arg_payload $+...$--> Resource.release |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "com.google.common.io.Closeables")
    &:: "closeQuietly" <>$ capt_arg_payload $+...$--> Resource.release |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.zip.DeflaterOutputStream")
    &:: "finish" <>$ capt_arg_payload $+...$--> Resource.release_this_only |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Object")
    &:: "clone" $ capt_arg_payload $--> Object.clone |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "System")
    &:: "arraycopy" $ capt_arg_payload $+ any_arg $+ capt_arg_payload
    $+...$--> (fun src dest -> Basic.shallow_copy_model "System.arraycopy" dest src)
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "System")
    &:: "exit" <>--> Basic.early_exit |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_collection
    &:: "<init>" <>$ capt_arg_payload
    $--> Collection.init ~desc:"Collection.init()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_collection
    &:: "add" <>$ capt_arg_payload $+ capt_arg_payload
    $--> Collection.add ~desc:"Collection.add"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_list
    &:: "add" <>$ capt_arg_payload $+ any_arg $+ capt_arg_payload
    $--> Collection.add ~desc:"Collection.add()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_collection
    &:: "remove"
    &++> Collection.remove ~desc:"Collection.remove"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_collection
    &:: "isEmpty" <>$ capt_arg_payload
    $--> Collection.is_empty ~desc:"Collection.isEmpty()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_collection
    &:: "clear" <>$ capt_arg_payload
    $--> Collection.clear ~desc:"Collection.clear()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_collection
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str pushback_modeled)
    <>$ capt_arg_payload $+...$--> cpp_push_back_without_desc |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_map
    &:: "<init>" <>$ capt_arg_payload
    $--> Collection.init ~desc:"Map.init()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_map
    &:: "put" <>$ capt_arg_payload $+ capt_arg_payload $+ capt_arg_payload
    $--> Collection.put ~desc:"Map.put()" |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_map
    &:: "remove"
    &++> Collection.remove ~desc:"Map.remove()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_map
    &:: "get" <>$ capt_arg_payload $+ capt_arg_payload $--> Collection.get ~desc:"Map.get()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_map
    &:: "containsKey" <>$ capt_arg_payload $+ capt_arg_payload
    $--> Collection.get ~desc:"Map.containsKey()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_map
    &:: "isEmpty" <>$ capt_arg_payload
    $--> Collection.is_empty ~desc:"Map.isEmpty()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_map
    &:: "clear" <>$ capt_arg_payload
    $--> Collection.clear ~desc:"Map.clear()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_queue
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str pushback_modeled)
    <>$ capt_arg_payload $+...$--> cpp_push_back_without_desc |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "StringBuilder")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str pushback_modeled)
    <>$ capt_arg_payload $+...$--> cpp_push_back_without_desc |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "StringBuilder")
    &:: "setLength" <>$ capt_arg_payload
    $+...$--> Cplusplus.Vector.invalidate_references ShrinkToFit
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "String")
    &::+ (fun _ proc_name_str -> StringSet.mem proc_name_str pushback_modeled)
    <>$ capt_arg_payload $+...$--> cpp_push_back_without_desc |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Integer")
    &:: "<init>" $ capt_arg_payload $+ capt_arg_payload $--> Integer.init
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Integer")
    &:: "equals" $ capt_arg_payload $+ capt_arg_payload $--> Integer.equals
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Integer")
    &:: "intValue" <>$ capt_arg_payload $--> Integer.int_val
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Integer")
    &:: "valueOf" <>$ capt_arg_payload $--> Integer.value_of
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Boolean")
    &:: "<init>" $ capt_arg_payload $+ capt_arg_payload $--> Boolean.init
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Boolean")
    &:: "equals" $ capt_arg_payload $+ capt_arg_payload $--> Boolean.equals
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Boolean")
    &:: "booleanValue" <>$ capt_arg_payload $--> Boolean.boolean_val
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Boolean")
    &:: "valueOf" <>$ capt_arg_payload $--> Boolean.value_of
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Optional")
    &:: "of" <>$ capt_arg_payload $--> Optional.of_
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Optional")
    &:: "ofNullable" <>$ capt_arg_payload $--> Optional.of_
  ; +map_context_tenv (PatternMatch.Java.implements "java.util.Optional")
    &:: "get" <>$ capt_arg_payload $--> Optional.get
  ; +map_context_tenv (PatternMatch.Java.implements_google "common.base.Preconditions")
    &:: "checkNotNull" $ capt_arg_payload $+...$--> Preconditions.check_not_null |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_google "common.base.Preconditions")
    &:: "checkState" $ capt_arg_payload $+...$--> Preconditions.check_state_argument
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_google "common.base.Preconditions")
    &:: "checkArgument" $ capt_arg_payload $+...$--> Preconditions.check_state_argument
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_iterator
    &:: "remove" <>$ capt_arg_payload $+...$--> Iterator.remove ~desc:"remove" |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_map
    &:: "putAll" <>$ capt_arg_payload $+...$--> cpp_push_back_without_desc |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_collection
    &:: "get" <>$ capt_arg_payload $+ capt_arg_payload
    $--> Cplusplus.Vector.at ~desc:"Collection.get()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_list
    &:: "set" <>$ capt_arg_payload $+ any_arg $+ capt_arg_payload $--> Collection.set
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_iterator
    &:: "hasNext"
    &--> Basic.nondet ~desc:"Iterator.hasNext()"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_enumeration
    &:: "hasMoreElements"
    &--> Basic.nondet ~desc:"Enumeration.hasMoreElements()"
    |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Iterable")
    &:: "iterator" <>$ capt_arg_payload
    $+...$--> Iterator.constructor ~desc:"Iterable.iterator"
    |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_iterator
    &:: "next" <>$ capt_arg_payload
    $!--> Iterator.next ~desc:"Iterator.next()"
    |> with_non_disj
  ; +BuiltinDecl.(match_builtin __instanceof)
    <>$ capt_arg_payload $+ capt_exp $--> instance_of |> with_non_disj
  ; +map_context_tenv PatternMatch.Java.implements_enumeration
    &:: "nextElement" <>$ capt_arg_payload
    $!--> (fun x ->
    Cplusplus.Vector.at ~desc:"Enumeration.nextElement" x (AbstractValue.mk_fresh (), []) )
    |> with_non_disj
  ; -"java.lang.AssertionError" &:: "<init>" <>$ capt_arg $--> assertion_error
    (* Stop the normal path at Intrinsics throwers.
       Keep null-check handling separate to preserve Java-to-Kotlin null-flow diagnostics. *)
  ; -"kotlin.jvm.internal.Intrinsics" &:: "throwUninitializedPropertyAccessException"
    &--> Basic.early_exit |> with_non_disj
  ; -"kotlin.jvm.internal.Intrinsics" &:: "throwUninitializedProperty" &--> Basic.early_exit
    |> with_non_disj
  ; -"kotlin.jvm.internal.Intrinsics" &:: "throwUndefinedForReified" &--> Basic.early_exit
    |> with_non_disj
  ; -"kotlin.jvm.internal.Intrinsics" &:: "throwAssert" &--> Basic.early_exit |> with_non_disj
  ; -"kotlin.jvm.internal.Intrinsics" &:: "throwIllegalArgument" &--> Basic.early_exit
    |> with_non_disj
  ; -"kotlin.jvm.internal.Intrinsics" &:: "throwIllegalState" &--> Basic.early_exit |> with_non_disj
  ; -"java.lang.Object" &:: "<init>" &--> Basic.skip |> with_non_disj
  ; +map_context_tenv (PatternMatch.Java.implements_lang "Object")
    &:: "equals"
    &--> Basic.nondet ~desc:"Object.equals"
    |> with_non_disj ]
  |> List.map ~f:(ProcnameDispatcher.Call.contramap_arg_payload ~f:ValueOrigin.addr_hist)
