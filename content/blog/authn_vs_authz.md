+++
title = "Distributed queries in an aggregate system"
date = 2026-06-27
draft = true
description = "How bindings let the query engine cross datasource boundaries while keeping each aggregate fully owned by one service — and how this differs from SQL federation and GraphQL."
tags = ["trellis", "identity", "query", "distributed"]

[extra]
series = "trellis"
+++

The difference between authentication and authorization has let to confusion in the past.
The evolution away from authentication as a fixed gate in trellis does complicate the relation between
these two related concepts further. As both are evaulated by the same schema based mechanism. 
One might argue that the distinction between the two does not exists in Trellis. 

However still a fundemental difference between the two conecpts we observe in trellis. 

Authentication data is part of aggregate and can be enhanced by exexuting tasks, in other words a user can try and reach this state by executing tasks, a specific authentication requirement can potentialy be reached by the user by performing actions.
