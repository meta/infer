(*
 * Copyright (c) Facebook, Inc. and its affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 *)

open! IStd
module F = Format
module L = Logging
open PulseBasicInterface
open PulseDomainInterface
open PulseResult.Let_syntax
module AddressSet = AbstractValue.Set
module AddressMap = AbstractValue.Map

(* TODO: this is a copy/paste of PulseInterproc's "materialize the pre-condition" phase with little
   modifications besides deleting code we don't need and doing the following renamings:
   - [callee] -> [rhs]
   - [caller] -> [lhs]
   - [call_state] -> [unification]

   The TODO part is that we don't need to "materialize" anything in the "current" (LHS) state based
   on the RHS so there is more code/functionality to remove (or refactor PulseInterproc to avoid the
   code duplication).  *)

type lhs_index_to_visit =
  { addr_lhs_dest: AbstractValue.t
  ; addr_lhs: ValueHistory.t
  ; access_lhs: Access.t
  ; addr_hist_rhs: AbstractValue.t * ValueHistory.t
  ; addr_rhs_changed_in_lhs: bool }

let pp_subst fmt subst =
  (AddressMap.pp ~pp_value:(fun fmt addr -> AbstractValue.pp fmt addr)) fmt subst


let to_rhs_value_ _astate subst x =
  (* TODO: this used to [canon_fst] the result, look into this *) AddressMap.find_opt x subst


type unification =
  { astate: AbductiveDomain.t
  ; subst: AbstractValue.t AddressMap.t  (** lhs -> rhs *)
  ; rev_subst: AbstractValue.t AddressMap.t
  ; visited: AddressSet.t
  ; array_indices_to_visit: lhs_index_to_visit list }

let incorporate_new_eqs new_eqs unification =
  let open PulseOperationResult.Import in
  let++ astate =
    let open SatUnsat.Import in
    AbductiveDomain.incorporate_new_eqs new_eqs unification.astate
    >>| AccessResult.of_abductive_result
  in
  (* TODO: is the comment below still relevant? *)
  (* we need to update [unification.rev_subst] so it always has canonical values in its domain

       no need to update the *range* of [unification.susbt] (which are also rhs values) similarly
       because values get normalized on the fly when we read from the map, eg in [to_rhs_value]

       no need to update the range of [unification.rev_subst] or the domain of [unification.subst]
       because we never learn new equalities about lhs variables (which have been normalized
       during summary creation) *)
  RevList.to_list new_eqs
  |> List.fold ~init:{unification with astate} ~f:(fun unification new_eq ->
      match (new_eq : Formula.new_eq) with
      | EqZero _ ->
          unification
      | Equal (v_old, v_new) -> (
        match AddressMap.find_opt v_old unification.rev_subst with
        | None ->
            unification
        | Some v_lhs_old ->
            (* TODO: there could already be a binding for [v_new], we should do something
                    similar to [visit] if so *)
            let rev_subst =
              AddressMap.remove v_old unification.rev_subst |> AddressMap.add v_new v_lhs_old
            in
            {unification with rev_subst} ) )


let to_rhs_value unification x = to_rhs_value_ unification.astate unification.subst x

let pp_unification fmt
    ({astate; subst; rev_subst; visited; array_indices_to_visit}
     [@warning "+missing-record-field-pattern"] ) =
  F.fprintf fmt
    "@[<v>{ astate=@[%a@];@,\
    \ subst=@[%a@];@,\
    \ rev_subst=@[%a@];@,\
    \ visited=@[%a@]@,\
    \ array_indices_to_visit=@[%a@]@}@]"
    AbductiveDomain.pp astate pp_subst subst pp_subst rev_subst AddressSet.pp visited
    (Pp.seq (fun _ _ -> ()))
    array_indices_to_visit


let pp_unification = Pp.html_collapsible_block ~name:"Show/hide the call state" HTML pp_unification

let to_lhs_addr unification x = AddressMap.find_opt x unification.rev_subst

type contradiction =
  | Aliasing of
      { addr_rhs: AbstractValue.t
      ; addr_lhs: AbstractValue.t
      ; addr_lhs': AbstractValue.t
      ; unification: unification }
  | PathCondition of unsat_info
  | InvalidAccess

let pp_contradiction fmt = function
  | Aliasing {addr_rhs; addr_lhs; addr_lhs'; unification} ->
      F.fprintf fmt
        "address %a in rhs already bound to %a, not %a@\nnote: current call state was %a"
        AbstractValue.pp addr_rhs AbstractValue.pp addr_lhs' AbstractValue.pp addr_lhs
        pp_unification unification
  | PathCondition unsat_info ->
      F.fprintf fmt "path condition evaluates to false: %a" SatUnsat.pp_unsat_info unsat_info
  | InvalidAccess ->
      F.fprintf fmt "InvalidAccess"


exception Contradiction of contradiction

let raise_if_unsat = function
  | Sat x ->
      x
  | Unsat unsat_info ->
      raise_notrace (Contradiction (PathCondition unsat_info))


let fold_lhs_stack stack unification ~f =
  PulseResult.container_fold
    ~fold:(IContainer.fold_of_pervasives_map_fold (AbductiveDomain.Stack.fold ~pre_or_post:`Post))
    stack ~init:unification
    ~f:(fun unification (var, vo_lhs) ->
      match (var : Var.t) with
      | ProgramVar pvar ->
          let unification, vo_rhs =
            let astate, var_value = Stack.eval ValueHistory.epoch var unification.astate in
            if phys_equal astate unification.astate then (unification, var_value)
            else ({unification with astate}, var_value)
          in
          f pvar ~addr_hist_lhs:(ValueOrigin.addr_hist vo_lhs)
            ~addr_hist_rhs:(ValueOrigin.addr_hist vo_rhs) unification
      | LogicalVar _ ->
          Ok unification )


let and_aliasing_arith ~addr_lhs ~addr_rhs0 unification =
  match to_rhs_value unification addr_lhs with
  | Some addr_rhs' when not (AbstractValue.equal addr_rhs' addr_rhs0) ->
      let path_condition, new_eqs =
        Formula.and_equal_vars addr_rhs0 addr_rhs' unification.astate.AbductiveDomain.path_condition
        |> raise_if_unsat
      in
      let+ unification = incorporate_new_eqs new_eqs unification |> raise_if_unsat in
      {unification with astate= AbductiveDomain.set_path_condition path_condition unification.astate}
  | _ ->
      Ok unification


let and_restricted_arith ~addr_lhs ~addr_rhs unification =
  if AbstractValue.is_restricted addr_lhs && AbstractValue.is_unrestricted addr_rhs then
    (* [addr_lhs] is implicitly [≥0] but [addr_rhs] isn't, we need to propagate that fact to
       the rhs address (no need to do anything in all other cases) *)
    let+ astate =
      PulseArithmetic.prune_nonnegative ~depth:1 addr_rhs unification.astate |> raise_if_unsat
    in
    {unification with astate}
  else Ok unification


let visit unification ~lhs ~addr_lhs ~addr_hist_rhs =
  let addr_rhs = fst addr_hist_rhs in
  let check_if_alias =
    match to_lhs_addr unification addr_rhs with
    | Some addr_lhs' when not (AbstractValue.equal addr_lhs addr_lhs') ->
        if(* [addr_rhs] corresponds to several values in the lhs, see if that's a problem for
             unification, i.e. if both values are addresses in the lhs's heap, which means they must
             be disjoint. If so, raise a contradiction, but if not then continue as it just means
             that the lhs doesn't care about the value of these variables, but record that they are
             equal. *)
          [@alert "-deprecated"]
          (* we got these addresses from canonicalized sources already *)
          BaseMemory.mem (CanonValue.unsafe_cast addr_lhs) lhs.BaseDomain.heap
          && BaseMemory.mem (CanonValue.unsafe_cast addr_lhs') lhs.BaseDomain.heap
        then raise_notrace (Contradiction (Aliasing {addr_rhs; addr_lhs; addr_lhs'; unification}))
        else `NoAliasFound (and_aliasing_arith ~addr_lhs:addr_lhs' ~addr_rhs0:addr_rhs unification)
    | _ ->
        `NoAliasFound (Ok unification)
  in
  match check_if_alias with
  | `NoAliasFound unification ->
      let* unification in
      let* unification = and_aliasing_arith ~addr_lhs ~addr_rhs0:addr_rhs unification in
      let+ unification = and_restricted_arith ~addr_lhs ~addr_rhs unification in
      if AddressSet.mem addr_lhs unification.visited then (`AlreadyVisited, unification)
      else
        ( `NotAlreadyVisited
        , { unification with
            visited= AddressSet.add addr_lhs unification.visited
          ; subst= AddressMap.add addr_lhs addr_rhs unification.subst
          ; rev_subst= AddressMap.add addr_rhs addr_lhs unification.rev_subst } )
  | `AliasFound unification ->
      Ok (`AlreadyVisited, unification)


(** HACK: we don't need to update the [rev_subst] of a call state when generating a fresh value for
    the rhs because there's no chance that value appears anywhere else in the rhs state, hence we
    cannot possibly get clashes about that rhs value, which is the only thing [rev_subst] is used
    for. This is why this function is allowed to take only [subst] as argument and not a full call
    state. *)
let subst_find_or_new astate subst addr_lhs =
  match to_rhs_value_ astate subst addr_lhs with
  | None ->
      (* map restricted (≥0) values to restricted values to preserve their semantics *)
      let addr_rhs = AbstractValue.mk_fresh_same_kind addr_lhs in
      L.d_printfln "new subst %a <-> %a (fresh)" AbstractValue.pp addr_lhs AbstractValue.pp addr_rhs ;
      (AddressMap.add addr_lhs addr_rhs subst, addr_rhs)
  | Some addr_hist_rhs ->
      (subst, addr_hist_rhs)


let translate_access_to_rhs astate subst (access_lhs : Access.t) : _ * Access.t =
  match access_lhs with
  | ArrayAccess (typ, val_lhs) ->
      let subst, val_rhs = subst_find_or_new astate subst val_lhs in
      (subst, ArrayAccess (typ, val_rhs))
  | FieldAccess _ | Dereference ->
      (subst, access_lhs)


(** Unify the (abstract memory) subgraph of [lhs] reachable from [addr_lhs] in [unification.astate]
    starting from address [addr_rhs]. Report an error if some invalid addresses are traversed in the
    process. *)
let rec unify_lhs_from_address ~lhs ~addr_lhs ~addr_hist_rhs ~addr_rhs_changed_in_lhs unification =
  let* visited_status, unification =
    visit unification ~lhs:(lhs.AbductiveDomain.post :> BaseDomain.t) ~addr_lhs ~addr_hist_rhs
  in
  match visited_status with
  | `AlreadyVisited ->
      Ok unification
  | `NotAlreadyVisited ->
      let addr_rhs = fst addr_hist_rhs in
      L.d_printfln "visiting from address %a <-> %a" AbstractValue.pp addr_lhs AbstractValue.pp
        addr_rhs ;
      let addr_rhs_changed_in_lhs' =
        AbductiveDomain.AddressAttributes.get_written_to addr_rhs lhs |> Option.is_some
      in
      if Memory.exists_edge ~f:(fun _ -> true) addr_lhs lhs then
        unify_edges_from ~lhs ~addr_lhs ~addr_hist_rhs
          ~addr_rhs_changed_in_lhs:addr_rhs_changed_in_lhs' unification
      else if
        (* maybe the [addr_rhs] has been unfolded further by only reads since a previous iteration
             and is now visible in [lhs] (which represents the latest iteration), keep exploring
             then *)
        Memory.exists_edge ~f:(fun _ -> true) addr_rhs lhs && not addr_rhs_changed_in_lhs
      then
        unify_edges_from ~lhs ~addr_lhs:addr_rhs ~addr_hist_rhs
          ~addr_rhs_changed_in_lhs:addr_rhs_changed_in_lhs' unification
      else Ok unification


and unify_edges_from ~lhs ~addr_lhs ~addr_hist_rhs ~addr_rhs_changed_in_lhs unification =
  match
    BaseAddressAttributes.check_valid
      (AbductiveDomain.CanonValue.canon' unification.astate (fst addr_hist_rhs))
      (unification.astate.post :> BaseDomain.t).attrs
  with
  | Error _ ->
      raise_notrace (Contradiction InvalidAccess)
  | Ok () ->
      PulseResult.container_fold ~fold:(Memory.fold_edges addr_lhs) ~init:unification lhs
        ~f:(fun unification (access_lhs, (addr_lhs_dest, addr_lhs)) ->
          match (access_lhs : Access.t) with
          | ArrayAccess _ ->
              Ok
                { unification with
                  array_indices_to_visit=
                    {addr_lhs_dest; addr_lhs; access_lhs; addr_hist_rhs; addr_rhs_changed_in_lhs}
                    :: unification.array_indices_to_visit }
          | FieldAccess _ | Dereference ->
              (* only array accessess depend on abstract values and need translation *)
              let access_rhs = access_lhs in
              let astate, addr_hist_dest_rhs =
                Memory.eval_edge addr_hist_rhs access_rhs unification.astate
              in
              let unification = {unification with astate} in
              L.d_printfln "following lhs edge %a -> %a" Access.pp access_lhs AbstractValue.pp
                addr_lhs_dest ;
              unify_lhs_from_address ~lhs ~addr_lhs:addr_lhs_dest ~addr_hist_rhs:addr_hist_dest_rhs
                ~addr_rhs_changed_in_lhs unification )


let unify_lhs_from_array_index ~lhs
    {addr_lhs_dest; access_lhs; addr_hist_rhs; addr_rhs_changed_in_lhs} unification =
  let subst, access_rhs = translate_access_to_rhs unification.astate unification.subst access_lhs in
  let astate, addr_hist_dest_rhs = Memory.eval_edge addr_hist_rhs access_rhs unification.astate in
  let unification = {unification with astate; subst} in
  (* HACK: we should probably visit the value in the (array) access too, but since it's a value
     normally it shouldn't appear in the heap anyway so there should be nothing to visit. *)
  unify_lhs_from_address ~lhs ~addr_lhs:addr_lhs_dest ~addr_hist_rhs:addr_hist_dest_rhs
    ~addr_rhs_changed_in_lhs unification


let unify_lhs_from_array_indices ~lhs unification =
  let+ unification =
    PulseResult.list_fold unification.array_indices_to_visit ~init:unification
      ~f:(fun unification array_index_to_translate ->
        unify_lhs_from_array_index ~lhs array_index_to_translate unification )
  in
  {unification with array_indices_to_visit= []}


let unify_lhs_from_stack ~lhs unification =
  fold_lhs_stack lhs unification
    ~f:(fun _pvar ~addr_hist_lhs:(addr_lhs, _pre_hist) ~addr_hist_rhs unification ->
      unify_lhs_from_address ~lhs ~addr_lhs ~addr_hist_rhs ~addr_rhs_changed_in_lhs:false
        unification )


let unify lhs unification =
  unify_lhs_from_stack ~lhs unification >>= unify_lhs_from_array_indices ~lhs


let formula_imply unification ~(astate_entry : AbductiveDomain.t) ~(astate_lhs : AbductiveDomain.t)
    =
  let open IResult.Let_syntax in
  let* () =
    PulseFormula.implies_conditions_up_to ~subst:unification.rev_subst astate_lhs.path_condition
      ~implies:astate_lhs.path_condition
  in
  (* [astate_entry = astate_rhs * φ_entry]. We want to establish that [astate_entry] is
             compatible with conditions in [astate_rhs], which contains inferred constraints on the
             heap abstract values in [astate_entry].  i.e. [φ_entry ∧ lhs.path_condition] is SAT *)
  L.d_printfln "checking that we can enter the loop based on these conditions" ;
  PulseFormula.compatible_conditions astate_entry.path_condition astate_lhs.path_condition


let implies (astate_lhs : AbductiveDomain.t)
    ((astate_entry : AbductiveDomain.t), (astate_rhs : AbductiveDomain.t)) =
  L.d_printfln_escaped
    "Eternal Infinite Loop Check: Does this implication hold?@\n  @[%a@\n?⊢?@\n%a@]"
    AbductiveDomain.pp astate_lhs AbductiveDomain.pp astate_rhs ;
  let empty_unification =
    { astate= astate_rhs
    ; subst= AddressMap.empty
    ; rev_subst= AddressMap.empty
    ; visited= AddressSet.empty
    ; array_indices_to_visit= [] }
  in
  AbstractValue.throwaway_context
  @@ fun () ->
  match unify astate_lhs empty_unification with
  | exception Contradiction contradiction ->
      L.d_printfln "Contradiction when unifying: %a" pp_contradiction contradiction ;
      false
  | FatalError _ ->
      L.d_printfln "Fatal error when unifying." ;
      false
  | Recoverable (unification, _) | Ok unification -> (
      L.d_printfln
        "Substition found (lhs -> rhs):@\n  @[%a@]@\nThis implication holds:@\n  @[%a@\n⊢@\n%a@]"
        pp_subst unification.subst BaseDomain.pp_no_attrs
        (astate_lhs.post :> BaseDomain.t)
        BaseDomain.pp_no_attrs
        (astate_rhs.post :> BaseDomain.t) ;
      match formula_imply unification ~astate_entry ~astate_lhs with
      | Ok () ->
          true
      | Error (`Contradiction unsat_info) ->
          L.d_printfln_escaped "implication failed, UNSAT when adding pure facts:@\n  %s"
            (unsat_info.reason ()) ;
          false
      | Error (`NotImplied (phi, atom)) ->
          L.d_printfln_escaped "implication failed:@\n  @[%a@\n⊬ %a@]"
            (PulseFormulaPhi.pp_with_pp_var AbstractValue.pp)
            phi
            (PulseFormulaAtom.pp_with_pp_var AbstractValue.pp)
            atom ;
          false )


let abstract astate =
  astate |> AbductiveDomain.set_path_condition Formula.ttrue |> AbductiveDomain.Memory.dealias_post
