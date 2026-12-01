let test_simple =
  Oth.test ~name:"Test simple" (fun _ ->
      let plan_text =
        "Terraform used the selected providers to generate the following execution\n\
         plan. Resource actions are indicated with the following symbols:\n\
        \  + create\n\n\
         Terraform will perform the following actions:\n\n\
        \  # null_resource.bar will be created\n\
        \  + resource \"null_resource\" \"bar\" {\n\
        \      + id = (known after apply)\n\
        \    }\n\n\
        \  # null_resource.baz will be created\n\
        \  + resource \"null_resource\" \"baz\" {\n\
        \      + id = (known after apply)\n\
        \    }\n\n\
        \  # null_resource.foo will be created\n\
        \  ~ resource \"null_resource\" \"foo\" {\n\
        \      - id = (known after apply)\n\
        \    }\n\n\
         Plan: 3 to add, 0 to change, 0 to destroy."
      in
      let plan_diff =
        "Terraform used the selected providers to generate the following execution\n\
         plan. Resource actions are indicated with the following symbols:\n\
         +   create\n\n\
         Terraform will perform the following actions:\n\n\
        \  # null_resource.bar will be created\n\
         +   resource \"null_resource\" \"bar\" {\n\
         +       id = (known after apply)\n\
        \    }\n\n\
        \  # null_resource.baz will be created\n\
         +   resource \"null_resource\" \"baz\" {\n\
         +       id = (known after apply)\n\
        \    }\n\n\
        \  # null_resource.foo will be created\n\
         !   resource \"null_resource\" \"foo\" {\n\
         -       id = (known after apply)\n\
        \    }\n\n\
         Plan: 3 to add, 0 to change, 0 to destroy."
      in
      Oth.Assert.true_ (CCString.equal plan_diff (Terrat_plan_diff.transform plan_text)))

let test_tab_indented =
  Oth.test ~name:"Test a tab-indented marker" (fun _ ->
      let plan_text = "# a.b will be updated\n\t~ resource \"a\" \"b\" {\n\t  }\n" in
      let plan_diff = "# a.b will be updated\n!\t resource \"a\" \"b\" {\n\t  }\n" in
      Oth.Assert.true_ (CCString.equal plan_diff (Terrat_plan_diff.transform plan_text)))

let test = Oth.parallel [ test_simple; test_tab_indented ]

let () =
  Random.self_init ();
  Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)
