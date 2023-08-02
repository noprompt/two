module Language.Two.Eval where

import Language.Two.AST
    ( Control (..)
    , Pattern )

import Language.Two.Environment
    ( Environment
    , getDef
    , setDef
    , setSeed
    , getSeed )

import Language.Two.Logic
    ( Logic (..) )

import Prelude hiding (any)

eval :: Logic m => Control -> m Environment -> m Environment

eval (CAll a b) m
    = eval b $ eval a m
eval (CAny a b) m
    = any (eval a m) (eval b m)
eval (CDef i c) m
    = do
        env <- m
        maybe
            (pure $ setDef i c env)
            (const . fail $ "Definition " ++ i ++ " already exists")
            (getDef i env)
eval (CExe i) m
    = do
        env <- m
        maybe
            (fail $ "Definition " ++ i ++ " not found")
            (`eval` pure env)
            (getDef i env)
eval (CGet p) m
    = evalGet p m
eval (CNew a s) m
    = do
        env1 <- m
        env2 <- eval a $ pure $ setSeed s env1
        pure $ setSeed (getSeed env1) env2
eval (CNop _) m
    = m
eval (COne a b) m
    = one (eval a m) (eval b m)
eval _ _
    = undefined

evalGet :: Logic m => Pattern -> m Environment -> m Environment
evalGet = undefined

evalSet :: Logic m => Pattern -> m Environment -> m Environment
evalSet = undefined